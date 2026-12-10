#!/usr/bin/env ruby
require "minitest/autorun"
require "tmpdir"
require "timeout"
require "fileutils"
require "open3"
require "json"
require_relative "../libexec/homebrew-compat"

class CompatibilityTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def setup
    @tmp = Dir.mktmpdir("aria2-compat-")
    @prefix = File.join(@tmp, "brew prefix")
    @utils = File.join(@prefix, "Library/Homebrew/utils")
    @home = File.join(@tmp, "home")
    @config = File.join(@tmp, "config/homebrew")
    FileUtils.mkdir_p([@utils, @home, @config, File.join(@prefix, "bin"), File.join(@prefix, ".git")])
    %w[curl tool].each do |name|
      FileUtils.cp(File.join(__dir__, "fixtures/homebrew-#{name}.sh"), File.join(@utils, "#{name}.sh"))
    end
    @update_script = File.join(@utils, "auto-update.sh")
    @reviewed_update_script = File.read(File.join(ROOT, "libexec/reviewed-auto-update.sh"))
    File.write(@update_script, @reviewed_update_script)
    parser, _, status = Open3.capture3("/bin/bash", "-c", "command -v shfmt")
    raise "shfmt is required for compatibility tests" unless status.success?
    @parser = File.join(@prefix, "opt/shfmt/bin/shfmt")
    FileUtils.mkdir_p(File.dirname(@parser))
    File.symlink(parser.strip, @parser)
    @curl = File.join(@utils, "curl.sh")
    @env = ENV.to_h.reject { |key, _| key.start_with?("HOMEBREW_", "BREW_CURL_ARIA2_") }
    @env.merge!("HOME" => @home, "XDG_CONFIG_HOME" => File.dirname(@config),
                "XDG_CACHE_HOME" => File.join(@tmp, "cache"), "HOMEBREW_PREFIX" => @prefix,
                "PATH" => "#{@prefix}/bin:/usr/bin:/bin:/usr/sbin:/sbin", "TEST_PREFIX" => @prefix)
    File.write(File.join(@prefix, "bin/aria2c"), "#!/bin/bash\nexit 0\n")
    File.chmod(0755, File.join(@prefix, "bin/aria2c"))
    @brew = File.join(@prefix, "bin/brew")
    File.write(@brew, <<~'RUBY')
      #!/usr/bin/env ruby
      require "json"
      prefix = ENV.fetch("TEST_PREFIX")
      config = File.join(ENV.fetch("XDG_CONFIG_HOME"), "homebrew/brew.env")
      if File.file?(config)
        File.readlines(config).each { |l| k,v=l.chomp.split("=",2); ENV[k]=v if k && v && k.start_with?("HOMEBREW_") }
      end
      env = ENV.to_h.merge("HOMEBREW_REPOSITORY" => prefix, "HOMEBREW_PREFIX" => prefix,
        "HOMEBREW_LIBRARY" => "#{prefix}/Library", "HOMEBREW_CORE_REPOSITORY" => "#{prefix}/Library/Taps/homebrew/homebrew-core",
        "HOMEBREW_CASK_REPOSITORY" => "#{prefix}/Library/Taps/homebrew/homebrew-cask")
      curl_sh = "#{prefix}/Library/Homebrew/utils/curl.sh"
      patched = File.file?(curl_sh) && File.read(curl_sh).include?("BEGIN brew-curl-aria2 selection")
      case ARGV.first
      when "--repository", "--prefix" then puts prefix
      when "ruby"
        if ARGV.last.include?("JSON.generate")
          env["HOMEBREW_AUTO_UPDATE_CHECKED"] = "1" unless ENV["HOMEBREW_NO_AUTO_UPDATE"]
          puts JSON.generate(env.select { |k,_| k.start_with?("HOMEBREW_") })
        else
          puts(patched && !ENV["HOMEBREW_FORCE_BREWED_CURL"] ? ENV["HOMEBREW_CURL_PATH"] : "/usr/bin/curl")
        end
      else
        record = {"args"=>ARGV,"patch"=>patched,"checked"=>ENV["HOMEBREW_AUTO_UPDATE_CHECKED"],
                  "tap"=>ENV["HOMEBREW_AUTO_UPDATE_TAP"],"skip"=>ENV["HOMEBREW_AUTO_UPDATE_SKIP_OUTDATED"],"event"=>"start"}
        File.open("#{prefix}/events", "a") { |f| f.puts JSON.generate(record) }
        if %w[update up update-reset].include?(ARGV.first)
          text = File.file?(curl_sh) ? File.read(curl_sh) : ""
          File.write(curl_sh, text + "\n# upstream addition\n") if File.file?(curl_sh)
          File.write("#{prefix}/.git/FETCH_HEAD", "updated")
          if ENV["TEST_UPSTREAM_DRIFT"]
            path="#{prefix}/Library/Homebrew/utils/curl.sh"
            File.write(path, File.read(path).sub("setup_curl()", "new_setup_curl()"))
          end
          exit ENV.fetch("TEST_UPDATE_RC", "0").to_i
        end
        sleep ENV.fetch("TEST_INSTALL_SLEEP", "0").to_f
        File.open("#{prefix}/events", "a") { |f| f.puts JSON.generate(record.merge("event"=>"end")) }
        exit ENV.fetch("TEST_INSTALL_RC", "0").to_i
      end
    RUBY
    File.chmod(0755, @brew)
    File.write(File.join(@config, "brew.env"), "OTHER_SETTING=keep\n")
    File.write(File.join(@home, ".zshrc"), "# user config\n")
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def ctl(*args)
    env = args.last.is_a?(Hash) ? args.pop : {}
    out, err, status = Open3.capture3(@env.merge(env), File.join(ROOT, "bin/brew-curl-aria2"), *args, :unsetenv_others => true)
    [out, err, status.exitstatus]
  end

  def enable
    out, err, rc = ctl("enable")
    assert_equal 0, rc, out + err
  end

  def wrap(*args)
    ctl("wrap", *args)
  end

  def events
    path = File.join(@prefix, "events")
    File.file?(path) ? File.readlines(path).map { |l| JSON.parse(l) } : []
  end

  def test_idempotence_and_disable_preserve_local_changes
    enable; enable
    assert_equal 1, File.read(@curl).scan("BEGIN brew-curl-aria2 selection").size
    assert_equal 1, File.read(File.join(@home, ".zshrc")).scan("BEGIN brew-curl-aria2 wrapper").size
    File.open(@curl,"a") { |f| f.puts "# unrelated local edit" }
    assert_equal 0, ctl("disable")[2]
    assert_includes File.read(@curl), "# unrelated local edit"
    refute_includes File.read(@curl), "BEGIN brew-curl-aria2"
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))
    assert_includes File.read(File.join(@config,"brew.env")), "OTHER_SETTING=keep"
    refute_includes File.read(File.join(@config,"brew.env")), "HOMEBREW_CURL_PATH="
    assert_equal 0, wrap("install", "wget")[2]
    refute events.last["patch"]
  end

  def test_explicit_update_reapplies_before_next_install
    enable
    assert_equal 0, wrap("update")[2]
    refute events.first["patch"], "patch must be removed before updating"
    assert_includes File.read(@curl), "# upstream addition"
    assert_includes File.read(@curl), "BEGIN brew-curl-aria2"
    assert_equal 0, wrap("install", "wget")[2]
    assert events.last["patch"]
    assert_equal 1, events.count { |e| e["args"].first == "update" }
  end

  def test_auto_update_then_install_and_third_party_tap
    enable
    assert_equal 0, wrap("install", "someone/tap/example")[2]
    update, install = events.select { |e| e["event"] == "start" }
    assert_equal ["update", "--auto-update"], update["args"]
    assert_equal "1", update["tap"]
    refute update["patch"]
    assert install["patch"]
    assert_equal "1", install["checked"]
    assert_equal ["install", "someone/tap/example"], install["args"]
  end

  def test_no_update_and_user_disabled_update
    enable
    File.write(File.join(@prefix, ".git/FETCH_HEAD"), "fresh")
    assert_equal 0, wrap("upgrade", "wget")[2]
    assert_equal 0, wrap("install", "wget", "HOMEBREW_NO_AUTO_UPDATE" => "1")[2]
    assert events.all? { |e| e["args"].first != "update" }
    assert events.all? { |e| e["patch"] }
  end

  def test_failure_status_and_update_reset
    enable
    out, err, rc = wrap("update", "TEST_UPDATE_RC" => "17")
    assert_equal 17, rc, out + err
    assert_includes File.read(@curl), "BEGIN brew-curl-aria2"
    FileUtils.rm_f(File.join(@prefix, ".git/FETCH_HEAD"))
    _, err, rc = wrap("upgrade", "TEST_UPDATE_RC" => "17", "TEST_INSTALL_RC" => "23")
    assert_equal 23, rc
    assert_includes err, "automatic update failed (17)"
    assert_equal 0, wrap("update-reset")[2]
    assert_includes File.read(@curl), "BEGIN brew-curl-aria2"
  end

  def test_source_drift_falls_back_without_rewriting
    enable
    _, err, rc = wrap("update", "TEST_UPSTREAM_DRIFT" => "1")
    assert_equal 0, rc
    assert_includes err, "unsupported setup_curl"
    refute_includes File.read(@curl), "BEGIN brew-curl-aria2"
    assert_includes File.read(@curl), "new_setup_curl()"
    assert_equal 0, wrap("install", "wget")[2]
    refute events.last["patch"]
  end

  def test_enable_fails_instead_of_claiming_success_when_patch_is_unsupported
    File.write(@curl, File.read(@curl).sub("setup_curl()", "new_setup_curl()"))
    out, err, rc = ctl("enable")
    refute_equal 0, rc, out + err
    assert_includes err, "Homebrew compatibility was not enabled"
    refute_includes File.read(@curl), "BEGIN brew-curl-aria2"
    refute File.file?(File.join(@config, "brew-curl-aria2.json")), "enable must not record state"
    assert_equal "OTHER_SETTING=keep\n", File.read(File.join(@config, "brew.env"))
    refute_includes File.read(File.join(@home, ".zshrc")), "BEGIN brew-curl-aria2"
  end

  def test_update_runs_homebrew_when_curl_sh_is_missing
    enable
    FileUtils.rm_f(@curl)
    out, err, rc = wrap("update")
    assert_equal 0, rc, out + err
    assert events.any? { |e| e["args"].first == "update" }, "brew update must still run"
    refute_includes err, "No such file"
  end

  def foreign_installation
    root = File.join(@tmp, "other brew")
    utils = File.join(root, "Library/Homebrew/utils")
    FileUtils.mkdir_p([utils, File.join(root, "bin")])
    FileUtils.cp(@curl, File.join(utils, "curl.sh"))
    brew = File.join(root, "bin/brew")
    File.write(brew, <<~RUBY)
      #!/usr/bin/env ruby
      root = #{root.inspect}
      case ARGV.first
      when "--prefix", "--repository" then puts root
      else
        File.open(File.join(root, "events"), "a") { |f| f.puts ARGV.inspect }
      end
    RUBY
    File.chmod(0755, brew)
    [root, brew, File.join(utils, "curl.sh")]
  end

  def config_snapshot(*paths)
    paths.to_h { |path| [path, File.file?(path) ? [File.binread(path), File.stat(path).mode & 0777] : nil] }
  end

  def test_all_mutating_lifecycle_commands_reject_foreign_and_mixed_state
    enable
    other, other_brew, other_curl = foreign_installation
    state_path = File.join(@config, "brew-curl-aria2.json")
    env_path = File.join(@config, "brew.env")
    state = JSON.parse(File.read(state_path))
    paths = [state_path, env_path, @curl, other_curl, File.join(@home, ".zshrc"),
             File.join(@home, ".bashrc"), File.join(@home, ".bash_profile")]
    [
      state.merge("brew" => other_brew, "repository" => other),
      state.merge("brew" => @brew, "repository" => other),
      state.merge("brew" => other_brew, "repository" => @prefix),
      state.merge("brew" => other_brew, "repository" => other, "enabled" => false),
    ].each do |foreign|
      File.write(state_path, JSON.pretty_generate(foreign) + "\n")
      before = config_snapshot(*paths)
      [%w[enable], %w[disable], %w[repair-homebrew], %w[wrap install wget],
       %w[wrap update], %w[wrap --version], %w[wrap upgrade wget]].each do |args|
        out, err, rc = ctl(*args)
        refute_equal 0, rc, "#{args.inspect}: #{out}#{err}"
        assert_includes err, "refusing to change that installation"
        assert_equal before, config_snapshot(*paths), args.inspect
      end
      assert_empty events
      refute File.exist?(File.join(other, "events"))
    end
  end

  def test_foreign_state_cannot_redirect_a_loaded_wrapper_or_block_native_brew
    enable
    other, other_brew, other_curl = foreign_installation
    state_path = File.join(@config, "brew-curl-aria2.json")
    state = JSON.parse(File.read(state_path))
    File.write(state_path, JSON.generate(state.merge("brew" => other_brew, "repository" => other)))
    before = config_snapshot(state_path, @curl, other_curl)
    shell_rc = File.join(@home, ".bashrc")
    _, err, status = Open3.capture3(@env.merge("HOMEBREW_PREFIX" => other), "/bin/bash", "-c",
                                   'source "$1"; brew install wget', "shell", shell_rc, :unsetenv_others => true)
    assert status.success?, err
    assert_equal ["install", "wget"], events.last["args"]
    refute File.exist?(File.join(other, "events"))
    assert_equal before, config_snapshot(*before.keys)
  end

  def test_foreign_shell_wrapper_survives_other_config_homes
    enable
    other, _, _ = foreign_installation
    config = File.join(@tmp, "second config/homebrew")
    FileUtils.mkdir_p(config)
    download = File.join(config, "brew.env")
    File.write(download, "KEEP=1\n")
    FileUtils.cp(File.join(@prefix, "bin/aria2c"), File.join(other, "bin/aria2c"))
    rc = File.join(@home, ".bashrc")
    before = config_snapshot(rc, download)
    _, err, rc_status = ctl("enable", "XDG_CONFIG_HOME" => File.dirname(config),
                           "HOMEBREW_PREFIX" => other, "PATH" => "#{other}/bin:/usr/bin:/bin")
    refute_equal 0, rc_status
    assert_includes err, "belongs to another Homebrew"
    assert_equal before, config_snapshot(*before.keys)
  end

  def test_state_cannot_claim_a_third_party_downloader_or_unrelated_shell_file
    enable
    state_path = File.join(@config, "brew-curl-aria2.json")
    env_path = File.join(@config, "brew.env")
    unrelated = File.join(@tmp, "unrelated shell file")
    FileUtils.cp(File.join(@home, ".bashrc"), unrelated)
    state = JSON.parse(File.read(state_path)).merge("shim" => "/another/downloader", "rc_files" => [unrelated])
    File.write(state_path, JSON.generate(state))
    File.open(env_path, "a") { |file| file.puts "HOMEBREW_CURL_PATH=/another/downloader" }
    before = File.binread(unrelated)
    assert_equal 0, ctl("disable")[2]
    assert_includes File.read(env_path), "HOMEBREW_CURL_PATH=/another/downloader"
    assert_equal before, File.binread(unrelated)
  end

  def test_enable_preserves_read_only_config_and_binary_shell_content
    env_path = File.join(@config, "brew.env")
    File.chmod(0444, env_path)
    original = config_snapshot(env_path, @curl)
    _, err, status = ctl("enable")
    refute_equal 0, status
    assert_includes err, "is not writable"
    assert_equal original, config_snapshot(*original.keys)

    File.chmod(0600, env_path)
    zdir = File.join(@home, "配置")
    FileUtils.mkdir_p(zdir)
    rc = File.join(zdir, ".zshrc")
    initial = "# \xff original\n".b
    File.binwrite(rc, initial)
    out, err, status = ctl("enable", "ZDOTDIR" => zdir)
    assert_equal 0, status, out + err
    assert_equal 0, ctl("disable", "ZDOTDIR" => zdir)[2]
    assert_equal initial, File.binread(rc)
  end

  def test_enable_rolls_back_migration_when_a_later_rc_write_fails
    enable
    state_path = File.join(@config, "brew-curl-aria2.json")
    env_path = File.join(@config, "brew.env")
    stale = File.join(@prefix, "Cellar/brew-curl-aria2/0.1/libexec/curl-aria2")
    state = JSON.parse(File.read(state_path))
    state["shim"] = stale
    File.write(state_path, JSON.pretty_generate(state) + "\n")
    File.write(env_path, "OTHER_SETTING=keep\nHOMEBREW_CURL_PATH=#{stale}\nHOMEBREW_BREW_CURL_ARIA2_SHIM=#{stale}\n")
    File.chmod(0640, env_path)
    # Make the first patch and rc writes succeed, then fail on the second rc.
    loader = File.read(File.join(ROOT, "libexec/curl-loader.sh"))
    File.write(@curl, File.read(@curl).sub(loader, ""))
    bad_rc = File.join(@home, ".bashrc")
    File.write(bad_rc, HomebrewCompat::BEGIN_RC + "# missing end marker\n")
    paths = [state_path, env_path, @curl, bad_rc, File.join(@home, ".zshrc"),
             File.join(@home, ".bash_profile")]
    before = config_snapshot(*paths)
    out, err, rc = ctl("enable")
    refute_equal 0, rc, out + err
    assert_includes err, "invalid managed block"
    assert_equal before, config_snapshot(*paths)
  end

  def test_enable_failure_does_not_create_config_or_state_files
    env_path = File.join(@config, "brew.env")
    state_path = File.join(@config, "brew-curl-aria2.json")
    File.unlink(env_path)
    File.write(File.join(@home, ".bashrc"), HomebrewCompat::BEGIN_RC)
    before = config_snapshot(env_path, state_path, @curl, File.join(@home, ".zshrc"),
                             File.join(@home, ".bashrc"), File.join(@home, ".bash_profile"))
    out, err, rc = ctl("enable")
    refute_equal 0, rc, out + err
    assert_includes err, "invalid managed block"
    assert_equal before, config_snapshot(*before.keys)
  end

  def test_state_is_reloaded_under_shared_lock_before_any_write
    enable
    other, other_brew, other_curl = foreign_installation
    state_path = File.join(@config, "brew-curl-aria2.json")
    env_path = File.join(@config, "brew.env")
    state = JSON.parse(File.read(state_path))
    code = <<~'RUBY'
      require ARGV.shift
      compat = HomebrewCompat.new(ARGV.shift, ARGV.shift)
      STDOUT.sync = true
      puts "ready"
      begin
        exit compat.dispatch("enable", [])
      rescue StandardError => e
        warn e.message
        exit 1
      end
    RUBY
    lock_path = File.join(@config, "brew-curl-aria2.lock")
    File.open(lock_path, File::RDWR | File::CREAT, 0600) do |lock|
      lock.flock(File::LOCK_EX)
      Open3.popen3(@env, RbConfig.ruby, "-e", code,
                   File.join(ROOT, "libexec/homebrew-compat.rb"), @prefix,
                   File.join(ROOT, "libexec/curl-aria2"), :unsetenv_others => true) do |stdin, stdout, stderr, wait|
        stdin.close
        assert IO.select([stdout], nil, nil, 5), "child did not initialize"
        assert_equal "ready\n", stdout.gets
        File.write(state_path, JSON.pretty_generate(state.merge("brew" => other_brew, "repository" => other)) + "\n")
        before = config_snapshot(state_path, env_path, @curl, other_curl, File.join(@home, ".zshrc"))
        lock.flock(File::LOCK_UN)
        begin
          refute Timeout.timeout(5) { wait.value }.success?
        ensure
          Process.kill("KILL", wait.pid) if wait.alive?
        end
        assert_includes stderr.read, "refusing to change that installation"
        assert_equal before, config_snapshot(*before.keys)
      end
    end
  end

  def test_status_and_disable_survive_missing_curl_sh
    enable
    FileUtils.rm_f(@curl)
    out, err, rc = ctl("status")
    assert_equal 0, rc, out + err
    assert_includes out, "missing (no curl.sh in this Homebrew"
    out, err, rc = ctl("disable")
    assert_equal 0, rc, out + err
    assert_equal false, JSON.parse(File.read(File.join(@config, "brew-curl-aria2.json")))["enabled"]
    assert_equal "OTHER_SETTING=keep\n", File.read(File.join(@config, "brew.env"))
  end

  def legacy_homebrew
    FileUtils.rm_f(@curl)
    File.write(File.join(@prefix, "Library/Homebrew/brew.sh"), <<~'BASH')
setup_curl() {
  if [[ -n "${HOMEBREW_FORCE_BREWED_CURL}" ]]
  then
    HOMEBREW_CURL="${HOMEBREW_PREFIX}/opt/curl/bin/curl"
  elif [[ -n "${HOMEBREW_CURL_PATH}" ]]
  then
    HOMEBREW_CURL="${HOMEBREW_CURL_PATH}"
  fi
}
    BASH
  end

  def test_legacy_homebrew_uses_environment_only_without_patching
    legacy_homebrew
    out, err, rc = ctl("enable")
    assert_equal 0, rc, out + err
    assert_includes out, "environment only"
    state = JSON.parse(File.read(File.join(@config, "brew-curl-aria2.json")))
    assert_equal "legacy-env", state["mode"]
    config = File.read(File.join(@config, "brew.env"))
    assert_includes config, "HOMEBREW_CURL_PATH=#{state['shim']}"
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))

    out, err, rc = ctl("status")
    assert_equal 0, rc, out + err
    assert_includes out, "environment only (Homebrew < 6.0.14)"
    assert_includes out, "not needed (HOMEBREW_CURL_PATH is selected directly)"

    assert_equal 0, wrap("update")[2]
    assert events.any? { |event| event["args"].first == "update" }
    refute File.file?(@curl), "legacy mode must not recreate curl.sh"

    out, err, rc = ctl("repair-homebrew")
    assert_equal 0, rc, out + err
    assert_includes out, "no patch is needed"

    assert_equal 0, ctl("disable")[2]
    assert_equal "OTHER_SETTING=keep\n", File.read(File.join(@config, "brew.env"))
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))
  end

  def test_reenabling_on_legacy_homebrew_removes_the_old_wrapper
    enable
    assert_includes File.read(File.join(@home, ".zshrc")), "BEGIN brew-curl-aria2 wrapper"
    legacy_homebrew
    out, err, rc = ctl("enable")
    assert_equal 0, rc, out + err
    state = JSON.parse(File.read(File.join(@config, "brew-curl-aria2.json")))
    assert_equal "legacy-env", state["mode"]
    assert_equal [], state["rc_files"]
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))
  end

  def test_enable_fails_when_neither_layout_is_supported
    FileUtils.rm_f(@curl)
    File.write(File.join(@prefix, "Library/Homebrew/brew.sh"),
               "setup_curl() {\n  HOMEBREW_CURL=\"/usr/bin/curl\"\n}\n")
    out, err, rc = ctl("enable")
    refute_equal 0, rc, out + err
    assert_includes err, "does not select HOMEBREW_CURL_PATH directly"
    refute File.file?(File.join(@config, "brew-curl-aria2.json")), "enable must not record state"
    assert_equal "OTHER_SETTING=keep\n", File.read(File.join(@config, "brew.env"))
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))
  end

  def test_reformatted_update_script_ignores_unrelated_functions
    enable
    inline = @reviewed_update_script.gsub(/^(.*\(\))\n\{\n/, "\\1 {\n")
    refute_equal @reviewed_update_script, inline
    File.write(@update_script, "# new comment\n" + inline + "\nunrelated() { echo ignored; }\n")

    _, err, rc = wrap("install", "someone/tap/example")
    assert_equal 0, rc, err
    assert_empty err
    update, install = events.select { |event| event["event"] == "start" }
    assert_equal [["update", "--auto-update"], ["install", "someone/tap/example"]], [update["args"], install["args"]]
    refute update["patch"]
    assert install["patch"]
    assert_equal "1", update["tap"]
    assert_equal "1", install["checked"]
  end

  def test_changed_update_script_uses_native_command_then_repairs
    enable
    cases = [
      [@reviewed_update_script.sub('="86400"', '="900"'), "function changed: auto-update"],
      [@reviewed_update_script.sub('brew update --auto-update', 'brew update --force'), "function changed: auto-update"],
      [@reviewed_update_script.sub('bump-formula-pr', 'changed-command'), "function changed: setup-auto-update"],
      [@reviewed_update_script.sub('local item=$1', 'local item=$2'), "function changed: check-array-membership"],
      [@reviewed_update_script + "\ntouch \"$TEST_PREFIX/probe-ran\"\n", "top-level statement"],
      [@reviewed_update_script + "\nsetup-auto-update() { :; }\n", "duplicate auto-update function"],
      [@reviewed_update_script + "\nfind() { :; }\n", "shadows find"],
      [@reviewed_update_script + "\nunrelated() { :; } &\n", "top-level statement"],
      [@reviewed_update_script + "\nif", "cannot parse the auto-update script"],
    ]
    cases.each do |script, message|
      File.write(@update_script, script)
      _, err, rc = wrap("install", "wget")
      assert_equal 0, rc, err
      assert_includes err, message
      refute events.last["patch"]
      assert_includes File.read(@curl), "BEGIN brew-curl-aria2"
      refute File.exist?(File.join(@prefix, "probe-ran"))
    end
  end

  def test_unusable_parser_preserves_exact_match_and_native_fallback
    enable
    File.unlink(@parser)
    File.write(@parser, "#!/bin/bash\nexit 127\n")
    File.chmod(0755, @parser)
    assert_equal 0, wrap("install", "wget")[2]
    assert events.last["patch"]
    File.write(@update_script, @reviewed_update_script + "\n# new comment\n")
    _, err, rc = wrap("install", "wget")
    assert_equal 0, rc, err
    assert_includes err, "cannot parse the auto-update script"
    refute events.last["patch"]
    assert_includes File.read(@curl), "BEGIN brew-curl-aria2"
  end

  def test_upstream_update_intervals
    enable
    head = File.join(@prefix, ".git/FETCH_HEAD")
    File.write(head,"fetched"); old=Time.now-600; File.utime(old,old,head)
    assert_equal 0, wrap("install", "wget")[2]
    refute events.any? { |e| e["args"].first == "update" }
    assert_equal 0, wrap("install", "someone/tap/example")[2]
    assert events.any? { |e| e["args"].first == "update" }
  end

  def test_shell_wrappers_keep_arguments_and_disabled_passthrough
    enable
    %w[/bin/bash /bin/zsh].each do |shell|
      next unless File.executable?(shell)
      rcfile=File.join(@home, shell.end_with?("zsh") ? ".zshrc" : ".bashrc")
      # Avoid startup files outside the fixture; source the managed loader explicitly.
      script='source "$1"; brew install "name with spaces" --force'
      _, err, status=Open3.capture3(@env.merge("HOMEBREW_NO_AUTO_UPDATE"=>"1"),shell,"-c",script,"shell",rcfile,:unsetenv_others=>true)
      assert status.success?, err
      assert_equal ["install","name with spaces","--force"], events.last["args"]
      # Queries must bypass Ruby/state parsing even if the state is damaged.
      state=File.join(@config,"brew-curl-aria2.json")
      saved=File.read(state)
      File.write(state,"invalid json")
      _,err,status=Open3.capture3(@env,shell,"-c",'source "$1"; brew --version',"shell",rcfile,:unsetenv_others=>true)
      assert status.success?,err
      File.write(state,saved)
    end
  end

  def test_concurrent_wrapped_commands_are_serial
    enable
    env=@env.merge("HOMEBREW_NO_AUTO_UPDATE"=>"1","TEST_INSTALL_SLEEP"=>"0.3")
    second_config = File.join(@tmp, "separate-config/homebrew")
    FileUtils.mkdir_p(second_config)
    %w[brew.env brew-curl-aria2.json].each { |name| FileUtils.cp(File.join(@config, name), second_config) }
    other_env = env.merge("XDG_CONFIG_HOME" => File.dirname(second_config), "XDG_CACHE_HOME" => File.join(@tmp, "separate-cache"))
    pids = [env, other_env].map do |child_env|
      Process.spawn(child_env, File.join(ROOT, "bin/brew-curl-aria2"), "wrap", "install", "wget",
                    :out => File::NULL, :err => File::NULL, :unsetenv_others => true)
    end
    pids.each { |pid| _,s=Process.wait2(pid); assert s.success? }
    assert_equal %w[start end start end], events.map { |e| e["event"] }
  end

  def test_interrupted_child_releases_lock_and_next_call_repairs
    enable
    File.write(File.join(@prefix, ".git/FETCH_HEAD"), "fresh")
    pid=Process.spawn(@env.merge("TEST_INSTALL_SLEEP"=>"30"),File.join(ROOT,"bin/brew-curl-aria2"),"wrap","install","wget",:out=>File::NULL,:err=>File::NULL,:unsetenv_others=>true)
    deadline=Time.now+5
    sleep 0.02 until events.any? || Time.now>deadline
    assert events.any?, "install did not start"
    Process.kill("TERM",pid)
    _,s=Process.wait2(pid)
    assert_equal 143,s.exitstatus
    assert_equal 0,wrap("install","wget")[2]
    assert events.last["patch"]
  ensure
    begin Process.kill("KILL",pid) if pid; rescue Errno::ESRCH; end
  end

  def test_actual_selector_precedence_version_validation_and_system_state
    enable
    brewed = File.join(@prefix, "opt/curl/bin/curl")
    custom = File.join(@tmp, "custom curl")
    FileUtils.mkdir_p(File.dirname(brewed))
    File.write(brewed, "#!/bin/bash\necho 'curl 99.0.0'\n")
    File.write(custom, "#!/bin/bash\necho 'curl 8.0.0'\n")
    File.chmod(0755, brewed, custom)
    selector = File.join(@tmp, "curl-selection.sh")
    FileUtils.cp(File.join(ROOT, "libexec/curl-selection.sh"), selector)
    script = <<~'BASH'
      numeric() { local a b c; IFS=. read -r a b c <<< "$1"; printf '%d%03d%03d\n' "${a:-0}" "${b:-0}" "${c:-0}"; }
      source "$HOMEBREW_LIBRARY/Homebrew/utils/tool.sh"
      source "$HOMEBREW_LIBRARY/Homebrew/utils/curl.sh"
      setup_curl
      printf '%s\n' "$HOMEBREW_CURL" "$HOMEBREW_CURL_VERSION" "$HOMEBREW_CURL_VERSION_PATH" "$HOMEBREW_SYSTEM_TOOL_USABLE"
    BASH
    env = @env.merge("HOMEBREW_LIBRARY"=>File.join(@prefix,"Library"), "HOMEBREW_CACHE"=>File.join(@tmp,"selection-cache"),
                     "HOMEBREW_CURL_PATH"=>custom, "HOMEBREW_BREW_CURL_ARIA2_SHIM"=>custom)
    select = lambda do |overrides|
      out,err,status=Open3.capture3(env.merge(overrides),"/bin/bash","-c",script,:unsetenv_others=>true)
      assert status.success?,err
      out.lines.map(&:strip)
    end
    assert_equal [custom,"8.0.0",custom,"1"],select.call({})
    earlier_patch = File.read(@curl)
    File.open(selector, "a") { |file| file.puts 'HOMEBREW_SELECTED_TOOL_VERSION="8.1.0"' }
    assert_equal [custom, "8.1.0", custom, "1"], select.call({})
    assert_equal earlier_patch, File.read(@curl)
    FileUtils.rm_f(selector)
    assert_equal brewed, select.call({}).first
    FileUtils.cp(File.join(ROOT, "libexec/curl-selection.sh"), selector)
    assert_equal brewed,select.call("HOMEBREW_FORCE_BREWED_CURL"=>"1").first
    assert_equal brewed,select.call("HOMEBREW_BREW_CURL_ARIA2_SHIM"=>"").first
    File.write(custom,"#!/bin/bash\necho 'curl 7.0.0'\n")
    assert_equal brewed,select.call({}).first
    File.write(custom,"#!/bin/bash\necho 'curl 99.0.0'\nexit 1\n")
    assert_equal brewed,select.call({}).first
  end

  def test_next_line_setup_curl_brace_is_patchable_and_reversible
    upstream = File.read(@curl).sub("setup_curl() {\n", "setup_curl()\n{\n")
    File.write(@curl, upstream)

    enable
    assert_includes File.read(@curl), "BEGIN brew-curl-aria2 selection"
    assert_equal 0, ctl("disable")[2]
    assert_equal upstream, File.read(@curl)
  end

  def test_manual_repair_and_modified_patch_protection
    assert_equal 1,ctl("repair-homebrew")[2]
    enable
    block=File.read(File.join(ROOT,"libexec/curl-loader.sh"))
    File.write(@curl,File.read(@curl).sub(block,""))
    assert_equal 0,ctl("repair-homebrew")[2]
    assert_equal 1,File.read(@curl).scan("BEGIN brew-curl-aria2 selection").size
    File.write(@curl,File.read(@curl).sub("  # END brew-curl-aria2 selection v2", "  # User edit\n  # END brew-curl-aria2 selection v2"))
    before=File.read(@curl)
    _,err,rc=ctl("repair-homebrew")
    assert_equal 1,rc
    assert_includes err,"unrecognized or modified aria2 patch"
    assert_equal before,File.read(@curl)
  end

  def test_legacy_selection_migrates_during_automatic_update
    enable
    loader = File.read(File.join(ROOT, "libexec/curl-loader.sh"))
    legacy = File.read(File.join(__dir__, "fixtures/curl-selection-v1.sh"))
    pristine = File.read(@curl).sub(loader, "")
    File.write(@curl, pristine.sub(HomebrewCompat::ANCHOR, legacy + HomebrewCompat::ANCHOR))

    assert_equal 0, wrap("upgrade", "wget")[2]
    update, upgrade = events.select { |event| event["event"] == "start" }
    assert_equal ["update", "--auto-update"], update["args"]
    refute update["patch"]
    assert upgrade["patch"]
    assert_equal pristine.sub(HomebrewCompat::ANCHOR, loader + HomebrewCompat::ANCHOR) + "\n# upstream addition\n",
                 File.read(@curl)
  end

  def test_legacy_selection_is_reversible_with_disable
    enable
    loader = File.read(File.join(ROOT, "libexec/curl-loader.sh"))
    legacy = File.read(File.join(__dir__, "fixtures/curl-selection-v1.sh"))
    pristine = File.read(@curl).sub(loader, "")
    File.write(@curl, pristine.sub(HomebrewCompat::ANCHOR, legacy + HomebrewCompat::ANCHOR))

    assert_equal 0, ctl("disable")[2]
    assert_equal pristine, File.read(@curl)
    assert_equal 0, ctl("disable")[2]
    assert_equal pristine, File.read(@curl)
  end

  def test_conflicting_patches_never_block_brew_or_leave_managed_configuration
    enable
    installed = File.read(@curl)
    loader = File.read(File.join(ROOT, "libexec/curl-loader.sh"))
    conflicts = [
      installed.sub(loader, loader.sub("    source", "    # local edit\n    source")),
      installed.sub("  # END brew-curl-aria2 selection v2\n", ""),
      installed.sub(loader, loader + loader),
    ]
    conflicts.each do |conflict|
      File.write(@curl, conflict)
      [["update", "TEST_UPDATE_RC"], ["upgrade", "TEST_INSTALL_RC"]].each do |command, exit_variable|
        FileUtils.rm_f(File.join(@prefix, "events"))
        FileUtils.rm_f(File.join(@prefix, ".git/FETCH_HEAD"))
        args = command == "upgrade" ? [command, "wget"] : [command]
        _, error, code = wrap(*args, exit_variable => "23")
        assert_equal 23, code, error
        assert_includes error, "continuing with the unpatched Homebrew"
        starts = events.select { |event| event["event"] == "start" }.map { |event| event["args"] }
        # A failed patch must not block the command, nor the auto-update that
        # Homebrew itself still performs first.
        assert_equal args, starts.last, error
        assert starts.all? { |start| start.first == "update" || start == args }, error
        assert_equal conflict, File.read(@curl).delete_suffix("\n# upstream addition\n") if command == "update"
        File.write(@curl, conflict)
      end
    end

    config = File.join(@config, "brew.env")
    File.open(config, "a") { |file| file.puts "HOMEBREW_CURL_PATH=/another/downloader" }
    _, error, code = ctl("disable")
    assert_equal 0, code, error
    assert_includes error, "downloader disabled"
    assert_equal conflicts.last, File.read(@curl)
    assert_equal "OTHER_SETTING=keep\nHOMEBREW_CURL_PATH=/another/downloader\n", File.read(config)
    assert_equal "# user config\n", File.read(File.join(@home, ".zshrc"))
    assert_equal 0, ctl("disable")[2]
  end
end
