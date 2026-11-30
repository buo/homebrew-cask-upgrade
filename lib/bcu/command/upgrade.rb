# frozen_string_literal: true

require "bcu/compat"
require "bcu/module/pin"

module Bcu
  class Upgrade < Command
    include Utils::Output::Mixin

    def process(_args, options)
      return run_process(options) if $stdout.tty?

      Bcu::Compat.redirect_stdout($stderr) do
        run_process(options)
      end
    end

    def run_process(options)
      unless options.quiet
        ohai "Options"
        auto_update_message = Formatter.colorize(options.all, options.all ? "green" : "red")
        puts "Include auto-update (-a): #{auto_update_message}"
        latest_message = Formatter.colorize(options.force, options.force ? "green" : "red")
        puts "Include latest (-f): #{latest_message}"
        include_mas_message = Formatter.colorize(options.include_mas, options.include_mas ? "green" : "red")
        puts "Include mac app store (--include-mas): #{include_mas_message}" if options.include_mas
      end

      unless options.no_brew_update
        ohai "Updating Homebrew"
        puts Cask.brew_update(options.verbose).stdout
      end

      installed = Cask.installed_apps(options)
      include_mas_applications installed if options.include_mas

      ohai "Finding outdated apps"
      outdated, state_info, installed = find_outdated_apps(installed, options)
      Formatter.print_app_table(installed, state_info, options) unless options.quiet
      if outdated.empty?
        puts "No outdated apps found." if options.quiet
        cleanup(options, true)
        return
      end

      ohai "Found outdated apps"
      Formatter.print_app_table(outdated, state_info, options)
      printf "\n"

      exit(outdated.length) if options.report_only

      if !options.interactive && !options.force_yes
        printf "Do you want to upgrade %<apps>s or enter [i]nteractive mode [y/i/N]? ",
               apps: Utils.pluralize("app", outdated.length, include_count: true)
        input = $stdin.gets.strip

        if input.casecmp("i").zero?
          options.interactive = true
        else
          return unless input.casecmp("y").zero?
        end
      end

      # In interactive flow we're not sure if we need to clean up
      cleanup_necessary = !options.interactive

      result = if options.interactive
        for_upgrade = to_upgrade_interactively outdated, options, state_info
        upgrade for_upgrade, options
      else
        upgrade outdated, options
      end

      cleanup(options, cleanup_necessary)

      # Exit with error code if any installations failed
      return if result[:failed].empty?

      failed_names = result[:failed].map { |app| app[:token] }.join(", ")
      onoe "Failed to upgrade: #{failed_names}"
      exit 1
    end

    private

    def cleanup(options, cleanup_necessary)
      should_cleanup = options.cleanup && cleanup_necessary
      return unless should_cleanup

      ohai "Running cleanup"
      verbose_flag = options.verbose ? "--verbose" : ""
      cmd = "brew cleanup #{verbose_flag}"
      system cmd.to_s
    end

    # Kept as a separate method to keep `run_process` readable.
    def include_mas_applications(installed) # rubocop:disable Homebrew/SingleUseMethod
      result = IO.popen(%w[mas list]).read
      mac_apps = result.split("\n")

      region = IO.popen(%w[mas config]).read.lines
                 .find { |l| l.start_with?("region") }.split.last.downcase

      mas_outdated = {}
      IO.popen(%w[mas outdated]).read.split("\n").each do |line|
        outdated_app = parse_mas_app line
        mas_outdated[outdated_app[:name]] = outdated_app[:new_version] if outdated_app[:new_version]
      end

      mac_apps.each do |app|
        data = parse_mas_app app
        next if data[:name].nil?

        new_version = mas_outdated[data[:name]]
        mas_cask = {
          cask:               nil,
          name:               data[:name],
          token:              data[:name],
          version_full:       new_version.nil? ? data[:installed_version] : new_version,
          version:            new_version.nil? ? data[:installed_version] : new_version,
          current_full:       data[:installed_version],
          current:            data[:installed_version],
          outdated?:          !new_version.nil?,
          auto_updates:       false,
          homepage:           "https://apps.apple.com/#{region}/app/id#{data[:id]}",
          installed_versions: [data[:installed_version]],
          mas:                true,
          mas_id:             data[:id],
        }
        installed.push(mas_cask)
      end
      installed.sort_by! { |cask| cask[:token] }
    end

    # Kept as a separate method to keep `run_process` readable.
    def to_upgrade_interactively(outdated, options, state_info) # rubocop:disable Homebrew/SingleUseMethod
      for_upgrade = []
      outdated.each do |app|
        formatting = Formatter.formatting_for_app(state_info, app, options)
        printf 'Do you want to upgrade "%<app>s", [p]in it to exclude it from updates or [q]uit [y/p/q/N]? ',
               app: Formatter.colorize(app[:token], formatting[0])
        input = $stdin.gets.strip

        if input.casecmp("p").zero?
          if app[:mas]
            onoe "Pinning is not yet supported for MAS applications."
          else
            cmd = Bcu::Pin::Add.new
            args = []
            args[1] = app[:token]
            cmd.process args, options
          end
        end

        exit 0 if input.casecmp("q").zero?

        for_upgrade.push app if input.casecmp("y").zero?
      end
      for_upgrade
    end

    def upgrade(apps, options)
      return { successful: [], failed: [] } if apps.blank?

      if apps.length > 1
        ohai "Upgrading #{apps.length} apps"
        if options.verbose
          apps.each do |app|
            puts "#{app[:token]} #{app[:current]} -> #{app[:version]}"
          end
        end
      else
        app = apps.first
        ohai "Upgrading #{app[:token]} to #{app[:version]}"
      end

      result = install apps, options

      # Only clean up successfully installed apps
      unless result[:successful].empty?
        ohai "Cleaning up old versions" if options.verbose
        result[:successful].each do |app|
          next if app[:mas]

          # Remove the old versions.
          app[:installed_versions].each do |version|
            system "rm", "-rf", "#{CASKROOM}/#{app[:token]}/#{Shellwords.escape(version)}" if version != "latest"
          end
        end
      end

      result
    end

    # Kept as a separate method to keep `upgrade` readable.
    def install(apps, options) # rubocop:disable Homebrew/SingleUseMethod
      verbose_flag = options.verbose ? " --verbose" : ""

      # Split MAS and Homebrew apps
      mas_apps, brew_apps = apps.partition { |app| app[:mas] }

      successful_apps = []
      failed_apps = []

      unless brew_apps.empty?
        # Pre-fetch all casks in parallel to speed up downloads
        brew_ids = brew_apps.map { |app| [app[:tap], app[:token]].compact.join("/") }
        fetch_cmd = "brew fetch --cask #{brew_ids.join(" ")}#{verbose_flag}"
        system fetch_cmd.to_s

        # Install each cask individually to handle partial failures
        # Successfully fetched casks will use the cache
        brew_apps.zip(brew_ids).each do |app, brew_id|
          brew_cmd = "brew reinstall #{options.install_options} #{brew_id} --force#{verbose_flag}"

          if system brew_cmd.to_s
            successful_apps << app
          else
            failed_apps << app
            onoe "Failed to upgrade #{app[:token]}"
          end
        end
      end

      # Install MAS apps individually as well
      mas_apps.each do |app|
        ohai "Upgrading Mac App Store app: #{app[:token]}" if options.verbose
        mas_cmd = "mas upgrade#{verbose_flag} #{app[:mas_id]}"

        if system mas_cmd.to_s
          successful_apps << app
        else
          failed_apps << app
          onoe "Failed to upgrade #{app[:token]}"
        end
      end

      { successful: successful_apps, failed: failed_apps }
    end

    # Kept as a separate method to keep `run_process` readable.
    def find_outdated_apps(installed, options) # rubocop:disable Homebrew/SingleUseMethod
      outdated = []
      state_info = Hash.new("")

      unless options.casks.empty?
        installed = installed.select do |app|
          found = false
          options.casks.each do |arg|
            # Support full glob patterns (*, ?, [abc], etc.)
            if arg == app[:token]
              found = true
            elsif arg.match?(/[*?\[\]]/)
              found = true if File.fnmatch(arg, app[:token], File::FNM_EXTGLOB)
            end
          end
          found
        end

        if installed.empty?
          cask = options.casks.first
          message = if options.casks.length > 1
            "No casks matching your arguments found."
          elsif cask.match?(/[*?\[]/)
            "No Cask matching \"#{cask}\" is installed."
          else
            "Cask \"#{cask}\" is not installed."
          end
          odie "#{Tty.red}#{message}#{Tty.reset}"
        end
      end

      installed.each do |app|
        version_latest = (app[:version] == "latest")
        if Pin.pinned.include?(app[:token])
          state_info[app] = "pinned"
        elsif (options.force && version_latest && app[:auto_updates] && options.all) ||
              (options.force && version_latest && !app[:auto_updates])
          outdated.push app
          state_info[app] = "forced to reinstall"
        elsif options.all && !version_latest && app[:auto_updates] && app[:outdated?]
          outdated.push app
          state_info[app] = "forced to upgrade"
        elsif !version_latest && !app[:auto_updates] && app[:outdated?]
          outdated.push app
          state_info[app] = "outdated"
        elsif version_latest || app[:outdated?]
          state_info[app] = "ignored"
        elsif app[:cask].nil?
          state_info[app] = "no cask available"
        end
      end

      [outdated, state_info, installed]
    end

    def parse_mas_app(app)
      match = app.strip.split(/^(\d+)\s+(.+?)\s+\((.+)\)$/)
      version_upgrade = match[3].split(" -> ")
      if version_upgrade.length == 2
        installed_version = version_upgrade[0]
        version = version_upgrade[1]
      else
        installed_version = match[3]
        version = nil
      end
      {
        id:                match[1],
        name:              match[2].downcase.strip,
        installed_version: installed_version,
        new_version:       version,
      }
    end
  end
end
