#!/usr/bin/env ruby
# Compatibility lifecycle. All subprocess arguments are arrays, never shell code.
require "json"
require "digest"
require "fileutils"
require "open3"
require "tempfile"
require "shellwords"
require "rbconfig"

class HomebrewCompat
  AUTO_UPDATE_DIGESTS = %w[
    171d6d5c5da4bfe1c3db446fb3d135f2e366de59970386a1359277fe97a5cf2b
    9e308a1c54b920553e7878225d80b69215653c8283f5baef6dff6333a1c45ed3
  ].freeze
  UPDATE_FUNCTIONS = %w[setup-auto-update auto-update check-array-membership].freeze
  UPDATE_COMMANDS = %w[brew exec find local shift return export unset printf].freeze
  BEGIN_RC = "# BEGIN brew-curl-aria2 wrapper v1\n".freeze
  END_RC = "# END brew-curl-aria2 wrapper v1\n".freeze
  ANCHOR = '  HOMEBREW_CURL="${HOMEBREW_SELECTED_TOOL:-/usr/bin/false}"' + "\n"

  class PatchConflict < StandardError; end

  SETUP_CURL_HEADER = /^setup_curl\(\)(?: |\n)\{\n/
  LEGACY_SELECTION_DIGESTS = %w[
    142a29269f72723f0df7e270fb63933e9f3b786d979271ebc60091a90c009d2e
  ].freeze

  def initialize(prefix, shim)
    @prefix, @shim = File.expand_path(prefix), File.expand_path(shim)
    @lib = File.dirname(File.expand_path(__FILE__))
    @control = File.expand_path("../bin/brew-curl-aria2", @lib)
    @config = File.join(ENV["XDG_CONFIG_HOME"] || Dir.home, "homebrew")
    @config = File.join(Dir.home, ".homebrew") unless ENV["XDG_CONFIG_HOME"]
    @state_path = File.join(@config, "brew-curl-aria2.json")
    @env_path = File.join(@config, "brew.env")
    @state = File.file?(@state_path) ? JSON.parse(File.read(@state_path)) : {}
    # Never let persisted metadata select the executable or repository.
    @brew = File.join(@prefix, "bin/brew")
    @repo = nil
  end

  def capture(*args)
    environment = { "BREW_CURL_ARIA2_WRAPPER_ACTIVE" => "1" }
    # A diagnostic `brew ruby` must not persistently enable developer mode.
    environment["HOMEBREW_DEVELOPER"] = "1" if args[1] == "ruby" && !ENV.key?("HOMEBREW_DEVELOPER")
    output, status = Open3.capture2(environment, *args)
    raise "command failed: #{args.first}" unless status.success?
    output.strip
  end

  def resolved_prefix
    @resolved_prefix ||= File.realpath(@prefix)
  rescue StandardError
    @resolved_prefix ||= @prefix
  end

  def same_file?(one, other)
    File.exist?(one) && File.exist?(other) && File.identical?(one, other)
  rescue StandardError
    false
  end

  # A shared state file must agree with BOTH identities. In particular a
  # correct brew path cannot legitimize a foreign recorded repository.
  def instance_owned?
    return true if @state.empty?

    brew = @state["brew"]
    repo = @state["repository"]
    return false unless brew.is_a?(String) && repo.is_a?(String)

    File.realpath(brew) == File.realpath(@brew) &&
      File.realpath(repo) == repository
  rescue StandardError
    false
  end

  def validate_instance!
    return if instance_owned?

    raise "the state file #{@state_path} records brew #{@state['brew'].inspect} and repository " \
          "#{@state['repository'].inspect}, but this command resolved #{resolved_prefix}; " \
          "refusing to change that installation. Run the recorded installation's own " \
          "brew-curl-aria2 disable, or inspect and remove stale state only if it is gone."
  end

  # HOMEBREW_CURL_PATH is ours when it names this plugin's shim, a shim recorded
  # earlier, or any release of the plugin under the resolved prefix. A keg
  # upgrade moves the Cellar path, so exact string comparison cannot decide.
  def owned_download_path?(value)
    return false if value.nil? || value.empty?

    return true if !@shim.to_s.empty? && value == @shim
    return true if @state["shim"] && value == @state["shim"]
    return true if same_file?(value, @shim)

    prefix = Regexp.escape(resolved_prefix)
    value.match?(%r{\A#{prefix}/(?:opt/brew-curl-aria2/libexec/curl-aria2|Cellar/brew-curl-aria2/[^/]+/libexec/curl-aria2)\z})
  end

  def repository
    @repo ||= capture(@brew, "--repository")
    raise "invalid Homebrew repository" unless File.directory?(File.join(@repo, "Library/Homebrew"))
    @repo = File.realpath(@repo)
  end

  def with_lock(path)
    raise "unsafe lock path: #{path}" if File.symlink?(path)
    File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0600) do |lock|
      lock.flock(File::LOCK_EX)
      yield
    end
  end

  def locked
    # The state and brew.env are shared between prefixes. Take their lock
    # before the repository lock, then reload and validate under both locks.
    FileUtils.mkdir_p(@config, :mode => 0700)
    with_lock(File.join(@config, "brew-curl-aria2.lock")) do
      @state = File.file?(@state_path) ? JSON.parse(File.read(@state_path)) : {}
      @repo = nil
      validate_instance!
      base = ENV["XDG_CACHE_HOME"] || File.join(Dir.home, "Library/Caches")
      dir = File.join(base, "brew-curl-aria2")
      FileUtils.mkdir_p(dir, :mode => 0700)
      path = File.join(dir, Digest::SHA256.hexdigest(repository) + ".lock")
      with_lock(path) do
        @state = File.file?(@state_path) ? JSON.parse(File.read(@state_path)) : {}
        @repo = nil
        validate_instance!
        yield
      end
    end
  end

  # Record writes during enable, then undo only our own changes if a later
  # step fails. Keep unrelated concurrent edits instead of overwriting them.
  def enable_transaction
    @journal = []
    begin
      yield
    rescue StandardError
      journal, @journal = @journal, nil
      journal.reverse_each do |path, before, mode, after|
        begin
          unless !File.symlink?(path) && File.file?(path) && File.binread(path) == after
            warn "brew-curl-aria2: rollback skipped externally changed file #{path}"
            next
          end
          before.nil? ? File.unlink(path) : atomic_write(path, before, mode)
        rescue StandardError => e
          warn "brew-curl-aria2: rollback failed for #{path}: #{e.message}"
        end
      end
      raise
    ensure
      @journal = nil
    end
  end

  def atomic_write(path, text, mode = nil)
    raise "refusing symlink: #{path}" if File.symlink?(path)
    FileUtils.mkdir_p(File.dirname(path), :mode => 0700)
    permissions = mode || (File.exist?(path) ? File.stat(path).mode & 0777 : 0600)
    before = File.binread(path) if @journal && File.exist?(path)
    before_mode = File.stat(path).mode & 0777 if @journal && File.exist?(path)
    Tempfile.create([".aria2-", ".tmp"], File.dirname(path)) do |tmp|
      tmp.write(text); tmp.flush; tmp.fsync; tmp.chmod(permissions)
      yield tmp.path if block_given?
      File.rename(tmp.path, path)
      @journal << [path, before, before_mode, text.b] if @journal
    end
  end

  def selection_block(original, loader)
    prefix = "brew-curl-aria2 selection"
    begins = original.scan(/# BEGIN #{prefix}/).size
    ends = original.scan(/# END #{prefix}/).size
    return nil if begins.zero? && ends.zero?

    block = original[/^  # BEGIN #{prefix} v(\d+)\n.*?^  # END #{prefix} v\1\n/m]
    function = original[/#{SETUP_CURL_HEADER}.*?^\}\n/m]
    if begins == 1 && ends == 1 && block && original.scan(SETUP_CURL_HEADER).size == 1 &&
       function && function.include?(block + ANCHOR) &&
       (block == loader || LEGACY_SELECTION_DIGESTS.include?(Digest::SHA256.hexdigest(block)))
      return block
    end

    raise PatchConflict, "unrecognized or modified aria2 patch; leaving Homebrew source unchanged"
  end

  def patch_path
    File.join(repository, "Library/Homebrew/utils/curl.sh")
  end

  # Homebrew before 6.0.14 has no utils/curl.sh: brew.sh's setup_curl reads
  # HOMEBREW_CURL_PATH directly, so the environment alone selects the shim.
  def legacy_layout?
    return false if File.file?(patch_path)

    path = File.join(repository, "Library/Homebrew/brew.sh")
    return false unless File.file?(path)

    function = File.read(path)[/^setup_curl\(\)(?: |\n)\{\n.*?^\}\n/m]
    !function.nil? && function.include?("HOMEBREW_CURL_PATH")
  end

  def mode
    @state["mode"] || (File.file?(patch_path) ? "patched" : "legacy-env")
  end

  def patch(remove = false)
    path = patch_path
    # A moved, renamed or checksummed curl.sh means there is nothing of ours to
    # patch (or unpatch). Treating that as an error would block `brew update`.
    return :absent unless File.file?(path)

    original = File.read(path)
    loader = File.read(File.join(@lib, "curl-loader.sh"))
    installed = selection_block(original, loader)
    return :applied if installed == loader && !remove
    return :absent if installed.nil? && remove

    clean = installed ? original.sub(installed, "") : original
    modified = clean
    unless remove
      function = clean[/#{SETUP_CURL_HEADER}.*?^\}\n/m]
      raise "unsupported setup_curl; leaving Homebrew unchanged" unless
        function && function.include?(ANCHOR) && clean.scan(SETUP_CURL_HEADER).size == 1 && clean.scan(ANCHOR).size == 1 &&
        function.include?('  select_tool curl "${HOMEBREW_MINIMUM_CURL_VERSION}"') &&
        function.include?('HOMEBREW_CURL_VERSION_PATH="${HOMEBREW_CURL}"')
      modified = clean.sub(ANCHOR, loader + ANCHOR)
    end
    atomic_write(path, modified) do |temporary|
      raise "patched curl.sh failed syntax check" unless system("/bin/bash", "-n", temporary)
      raise "Homebrew changed during patching" unless File.read(path) == original
    end
    remove ? :removed : :applied
  end

  def repair
    patch
    true
  rescue StandardError => e
    warn "brew-curl-aria2: #{e.message}; using normal curl where the plugin cannot be selected."
    false
  end

  def rc_files
    zdir = ENV["ZDOTDIR"] || Dir.home
    bash_login = %w[.bash_profile .bash_login .profile].map { |name| File.join(Dir.home, name) }.find { |p| File.file?(p) }
    [File.join(zdir, ".zshrc"), File.join(Dir.home, ".bashrc"), bash_login || File.join(Dir.home, ".bash_profile")].uniq
  end

  def edit_rc(path, add)
    path = File.realpath(path) if File.symlink?(path)
    text = File.exist?(path) ? File.read(path) : ""
    if text.include?(BEGIN_RC) || text.include?(END_RC)
      raise "invalid managed block in #{path}" unless text.scan(BEGIN_RC).size == 1 && text.scan(END_RC).size == 1
      text = text.sub(/#{Regexp.escape(BEGIN_RC)}.*?#{Regexp.escape(END_RC)}/m, "")
    end
    if add
      text += "\n" unless text.empty? || text.end_with?("\n")
      text += BEGIN_RC
      text += "export BREW_CURL_ARIA2_REAL_BREW=#{Shellwords.escape(@brew)}\n"
      text += "export BREW_CURL_ARIA2_CONTROL=#{Shellwords.escape(@control)}\n"
      text += ". #{Shellwords.escape(File.join(@lib, 'brew-wrapper.sh'))}\n"
      text += END_RC
    end
    atomic_write(path, text, File.exist?(path) ? nil : 0644)
    path
  end

  def download_config
    raise "refusing symlink: #{@env_path}" if File.symlink?(@env_path)
    raise "shim path cannot contain a newline" if @shim.include?("\n")

    original = File.file?(@env_path) ? File.read(@env_path) : ""
    original.lines.each do |line|
      next unless line.start_with?("HOMEBREW_CURL_PATH=")
      unless owned_download_path?(line.chomp.split("=", 2)[1])
        raise "#{@env_path} already sets HOMEBREW_CURL_PATH to another downloader. Review that setting before enabling."
      end
    end
    text = original.lines.reject do |line|
      line.start_with?("HOMEBREW_CURL_PATH=", "HOMEBREW_BREW_CURL_ARIA2_SHIM=")
    end.join
    text += "\n" unless text.empty? || text.end_with?("\n")
    text + "HOMEBREW_CURL_PATH=#{@shim}\nHOMEBREW_BREW_CURL_ARIA2_SHIM=#{@shim}\n"
  end

  def clear_download_config
    return unless File.file?(@env_path)

    original = File.read(@env_path)
    remaining = original.lines.reject do |line|
      line.start_with?("HOMEBREW_BREW_CURL_ARIA2_SHIM=") ||
        (line.start_with?("HOMEBREW_CURL_PATH=") && owned_download_path?(line.chomp.split("=", 2)[1]))
    end.join
    atomic_write(@env_path, remaining) unless original == remaining
  end

  def enable
    locked do
      enable_transaction do
        config = download_config
        previous_rc = @state.fetch("rc_files", [])
        # Decide the layout before touching state: a Homebrew this plugin cannot
        # support must not be reported as enabled, and must not leave state,
        # brew.env or shell rc changes behind.
        mode = if File.file?(patch_path)
          begin
            patch
          rescue StandardError => e
            raise "Homebrew compatibility was not enabled: #{e.message}; no settings were changed."
          end
          "patched"
        elsif legacy_layout?
          "legacy-env"
        else
          raise "Homebrew compatibility was not enabled: #{patch_path} does not exist " \
                "and this Homebrew does not select HOMEBREW_CURL_PATH directly " \
                "(Homebrew < 6.0.14 or a non-standard layout); no settings were changed."
        end

        @state = { "enabled" => true, "mode" => mode, "brew" => @brew, "repository" => repository,
                   "shim" => @shim, "control" => @control, "rc_files" => [] }
        atomic_write(@state_path, JSON.pretty_generate(@state) + "\n")
        atomic_write(@env_path, config)
        if mode == "patched"
          @state["rc_files"] = rc_files.map { |p| edit_rc(p, true) }
        else
          # Environment-only mode needs no wrapper. Remove one left behind by an
          # earlier release on the same machine.
          (previous_rc + rc_files).uniq.each do |path|
            next unless File.file?(path) && File.read(path).include?(BEGIN_RC)

            begin
              edit_rc(path, false)
            rescue StandardError => e
              warn "brew-curl-aria2: could not clean the shell wrapper from #{path}: #{e.message}"
            end
          end
        end
        atomic_write(@state_path, JSON.pretty_generate(@state) + "\n")
      end
    end
    if @state["mode"] == "legacy-env"
      puts "Homebrew compatibility enabled (environment only; #{patch_path} is not used by this Homebrew)."
    else
      puts "Homebrew compatibility enabled."
    end
  end

  def disable
    locked do
      clear_download_config
      next if @state.empty?

      @state["enabled"] = false
      @state.delete("mode")
      atomic_write(@state_path, JSON.pretty_generate(@state) + "\n")
      @state.fetch("rc_files", []).each { |path| edit_rc(path, false) }
      begin
        patch(true)
      rescue StandardError => e
        warn "brew-curl-aria2: downloader disabled; #{e.message} (#{patch_path})."
      end
    end
  end

  def enabled?
    return false unless @state["enabled"] == true && File.file?(@env_path)

    File.read(@env_path).lines.any? do |line|
      line.start_with?("HOMEBREW_CURL_PATH=") && owned_download_path?(line.chomp.split("=", 2)[1])
    end
  end

  def runtime_env
    json = capture(@brew, "ruby", "-e", 'require "json"; puts JSON.generate(ENV.select { |k, _| k.start_with?("HOMEBREW_") })')
    values = JSON.parse(json)
    values.delete("HOMEBREW_DEVELOPER") unless ENV.key?("HOMEBREW_DEVELOPER")
    # `brew ruby` itself calls auto-update for a non-updating command and sets
    # this flag. It describes the probe, not the user's install/upgrade.
    values.delete("HOMEBREW_AUTO_UPDATE_CHECKED") unless ENV.key?("HOMEBREW_AUTO_UPDATE_CHECKED")
    values
  end

  def run_child(env, *args)
    pid = Process.spawn(env.merge("BREW_CURL_ARIA2_WRAPPER_ACTIVE" => "1"), *args)
    previous = {}
    %w[INT TERM HUP].each do |signal|
      previous[signal] = Signal.trap(signal) do
        begin Process.kill(signal, pid); rescue Errno::ESRCH; end
      end
    end
    begin
      _, status = Process.wait2(pid)
      status.exitstatus || 128 + status.termsig
    ensure
      previous.each { |signal, handler| Signal.trap(signal, handler) }
    end
  end

  def update(env, args)
    if mode == "patched" && instance_owned?
      begin
        patch(true)
      rescue StandardError => e
        # `brew update` rewrites curl.sh; a failed patch must not stop Homebrew
        # itself from running with its normal curl.
        warn "brew-curl-aria2: #{e.message}; continuing with the unpatched Homebrew (#{patch_path})."
      end
    end
    begin
      run_child(env, @brew, *args)
    ensure
      repair if enabled? && mode == "patched" && instance_owned?
    end
  end

  def update_ast(source)
    bundled_shfmt = File.join(@prefix, "opt/shfmt/bin/shfmt")
    shfmt = File.executable?(bundled_shfmt) ? bundled_shfmt : "shfmt"
    output, _, status = Open3.capture3(shfmt, "-ln=bash", "-tojson", stdin_data: source)
    raise "cannot parse the auto-update script" unless status.success?

    ast = JSON.parse(output)
    raise "unsupported shfmt syntax tree" unless ast.is_a?(Hash) && ast["Type"] == "File" && ast["Stmts"].is_a?(Array)

    ast["Stmts"].each_with_object({}) do |stmt, functions|
      stmt = normalize_update_ast(stmt)
      cmd = stmt["Cmd"]
      unless stmt.keys == ["Cmd"] && cmd.is_a?(Hash) && cmd["Type"] == "FuncDecl"
        raise "auto-update script contains a top-level statement"
      end

      name = cmd.dig("Name", "Value")
      raise "invalid or duplicate auto-update function" unless name.is_a?(String) && !functions.key?(name)
      raise "auto-update function shadows #{name}" if UPDATE_COMMANDS.include?(name)

      functions[name] = cmd
    end
  end

  def normalize_update_ast(node)
    case node
    when Hash
      node.each_with_object({}) do |(key, value), result|
        next if key == "Comments"
        next if value.is_a?(Hash) && value.keys.sort == %w[Col Line Offset] && value.values.all? { |v| v.is_a?(Integer) }

        result[key] = normalize_update_ast(value)
      end
    when Array
      node.map { |element| normalize_update_ast(element) }
    else
      node
    end
  end

  def verify_update_script(path)
    source = File.read(path)
    return if AUTO_UPDATE_DIGESTS.include?(Digest::SHA256.hexdigest(source))

    reviewed = update_ast(File.read(File.join(@lib, "reviewed-auto-update.sh")))
    candidate = update_ast(source)
    UPDATE_FUNCTIONS.each do |name|
      unless reviewed.key?(name) && reviewed[name] == candidate[name]
        raise "auto-update function changed: #{name}"
      end
    end
  rescue Errno::ENOENT, JSON::ParserError => e
    raise "cannot validate the auto-update script (#{e.class})"
  end

  def decision(env, args)
    path = File.join(repository, "Library/Homebrew/utils/auto-update.sh")
    verify_update_script(path)
    env = env.merge("HOMEBREW_COMMAND" => args.first, "HOMEBREW_ARG_COUNT" => args.size.to_s)
    output, status = Open3.capture2(env, "/bin/bash", File.join(@lib, "auto-update-adapter.sh"), *args)
    raise "auto-update adapter failed" unless status.success?
    fields = output.split("\0", -1)
    raise "invalid auto-update decision" unless fields.size == 7 && %w[0 1].include?(fields[1])
    fields
  end

  def wrap(args)
    locked { wrap_locked(args) }
  end

  def wrap_locked(args)
    return run_child({}, @brew, *args) unless enabled?
    # Environment-only mode reads the shim directly, so there is no patch to
    # remove, no auto-update to coordinate and nothing to repair afterwards.
    return run_child({}, @brew, *args) if mode == "legacy-env"
    index = args.index { |arg| !arg.start_with?("-") }
    command = index && args[index]
    return run_child({}, @brew, *args) unless %w[install upgrade update up update-reset].include?(command)
    return run_child({}, @brew, *args) if args.any? { |a| %w[--help -h --version].include?(a) }
    # Leading global options are not silently rearranged into another command.
    if index != 0
      warn "brew-curl-aria2: leading global options bypass automatic repair; use brew COMMAND --options."
      return run_child({}, @brew, *args)
    end
    if %w[update up update-reset].include?(command)
      return update({}, args)
    end
    begin
      env = runtime_env
      fields = decision(env, args)
    rescue StandardError => e
      warn "brew-curl-aria2: cannot coordinate this Homebrew version (#{e.message}); keeping native command behaviour."
      return update({}, args)
    end
    if fields[1] == "1"
      update_env = env.merge("HOMEBREW_AUTO_UPDATING" => "1", "HOMEBREW_AUTO_UPDATE_CHECKED" => "1")
      %w[HOMEBREW_AUTO_UPDATE_TAP HOMEBREW_AUTO_UPDATE_SKIP_OUTDATED HOMEBREW_AUTO_UPDATE_CORE_TAP HOMEBREW_AUTO_UPDATE_CASK_TAP].each_with_index do |key, i|
        update_env[key] = fields[i + 2].empty? ? nil : fields[i + 2]
      end
      rc = update(update_env, ["update", "--auto-update"])
      return rc if rc >= 128
      warn "brew-curl-aria2: automatic update failed (#{rc}); continuing with available Homebrew data." unless rc == 0
    else
      repair if instance_owned?
    end
    # Only pass the handoff flag, not the pre-update snapshot of internal paths.
    run_child({ "HOMEBREW_AUTO_UPDATE_CHECKED" => fields[0].empty? ? nil : fields[0] }, @brew, *args)
  rescue PatchConflict => e
    warn "brew-curl-aria2: #{e.message}; running the original Homebrew command."
    run_child({}, @brew, *args)
  end

  def mode_description
    case @state["mode"]
    when "legacy-env" then "environment only (Homebrew < 6.0.14)"
    when "patched"
      File.file?(patch_path) ? "patched (utils/curl.sh)" : "patch missing (curl.sh is gone)"
    else
      @state["enabled"] == true ? "unknown (no recorded mode)" : "not enabled"
    end
  end

  def status
    puts "  Enable intent   : #{@state['enabled'] == true ? 'enabled' : 'disabled'}"
    validate_instance!
    puts "  Shell wrapper   : #{ENV['BREW_CURL_ARIA2_WRAPPER_LOADED'] == '1' ? 'loaded' : 'not observed in this shell'}"
    puts "  Mode            : #{mode_description}"
    path = patch_path
    patch_status = if File.file?(path)
      loader = File.read(File.join(@lib, "curl-loader.sh"))
      begin
        installed = selection_block(File.read(path), loader)
        { nil => "missing/unsupported", loader => "applied" }.fetch(installed, "legacy (run repair-homebrew to migrate)")
      rescue PatchConflict
        "unrecognized or modified"
      end
    else
      legacy_layout? ? "not needed (HOMEBREW_CURL_PATH is selected directly)" :
        "missing (no curl.sh in this Homebrew; compatibility patch not applied)"
    end
    puts "  Homebrew patch  : #{patch_status}"
    selected = begin
      capture(@brew, "ruby", "-e", 'require "utils/curl"; puts Utils::Curl.curl_path')
    rescue StandardError => e
      warn "brew-curl-aria2: #{e.message}"
      nil
    end
    puts "  Selected curl   : #{selected || 'unknown (Homebrew could not report it)'}"
    puts "  aria2 selected  : #{selected == @shim ? 'yes' : 'no'}"
  end

  def test(url)
    env = runtime_env
    selected = capture(@brew, "ruby", "-e", 'require "utils/curl"; puts Utils::Curl.curl_path')
    raise "Homebrew selected #{selected}, not #{@shim}" unless selected == @shim
    Dir.mktmpdir("brew-aria2-test-") do |dir|
      # The SHA is checked against an independent, real curl download.
      curl = File.executable?(File.join(@prefix, "opt/curl/bin/curl")) ? File.join(@prefix, "opt/curl/bin/curl") : "/usr/bin/curl"
      reference = File.join(dir, "reference")
      raise "reference download failed" unless run_child({}, curl, "--fail", "--location", "--silent", "--show-error", "--output", reference, url) == 0
      sha = Digest::SHA256.file(reference).hexdigest
      code = 'require "resource"; r=Resource.new("aria2-selftest"); r.url ENV.fetch("HOMEBREW_BREW_CURL_ARIA2_TEST_URL"); r.version "1.0"; r.sha256 ENV.fetch("HOMEBREW_BREW_CURL_ARIA2_TEST_SHA"); r.fetch; abort "checksum mismatch" unless Digest::SHA256.file(r.cached_download).hexdigest == ENV.fetch("HOMEBREW_BREW_CURL_ARIA2_TEST_SHA")'
      log = File.join(dir, "backend.log")
      rc = run_child({ "HOMEBREW_CACHE" => dir, "HOMEBREW_NO_AUTO_UPDATE" => "1", "HOMEBREW_DEVELOPER" => "1",
                       "HOMEBREW_BREW_CURL_ARIA2_LOG" => log, "HOMEBREW_BREW_CURL_ARIA2_TEST_URL" => url,
                       "HOMEBREW_BREW_CURL_ARIA2_TEST_SHA" => sha }, @brew, "ruby", "-e", code)
      raise "real brew download did not use aria2 or checksum failed" unless rc == 0 && File.file?(log) && File.read(log).include?("backend=aria2c")
      puts "PASS: real Homebrew Resource download, aria2 invocation and SHA-256 #{sha}"
    end
  end

  def dispatch(action, args)
    case action
    when "enable" then enable
    when "disable" then disable
    when "repair-homebrew"
      locked do
        validate_instance!
        raise "plugin is disabled; run enable first" unless enabled?
        if mode == "legacy-env"
          puts "This Homebrew selects HOMEBREW_CURL_PATH directly; no patch is needed."
          return 0
        end
        return repair ? 0 : 1
      end
    when "status" then status
    when "wrap" then return wrap(args)
    when "test"
      locked { test(args.fetch(0)) }
    else raise "unknown compatibility command"
    end
    0
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    action, prefix, shim = ARGV.shift(3)
    exit HomebrewCompat.new(prefix, shim).dispatch(action, ARGV)
  rescue StandardError => e
    warn "brew-curl-aria2: #{e.message}"
    exit 1
  end
end
