class Focus < Formula
  desc "Menu-bar app for blocking distractions and tracking focus sessions"
  homepage "https://github.com/advayc/focus"
  head "https://github.com/advayc/focus.git", branch: "main"

  depends_on "rust" => :build
  depends_on macos: :ventura

  def install
    # Homebrew manages the app and its login service.
    system "scripts/package.sh", "--app-dir", prefix, "--standalone"
  end

  service do
    run [opt_prefix/"Focus.app/Contents/MacOS/Focus", "--background"]
    keep_alive successful_exit: false
    log_path var/"log/focus.log"
    error_log_path var/"log/focus.log"
  end

  test do
    resources = prefix/"Focus.app/Contents/Resources"
    assert_predicate resources/"Blocked.wav", :file?
    refute_path_exists resources/"install-app.sh"
    helper = prefix/"Focus.app/Contents/MacOS/Focus"
    assert_match "Self-test passed", shell_output("\"#{helper}\" --self-test")
  end

  def caveats
    <<~EOS
      Start Focus in your menu bar and at login with:
        brew services start focus

      macOS may ask for administrator access when a block is first started.

      Without Homebrew, install or update with:
        curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
    EOS
  end
end
