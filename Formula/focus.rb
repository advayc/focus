class Focus < Formula
  desc "Menu-bar app for blocking distractions and tracking focus sessions"
  homepage "https://github.com/advayc/focus"
  head "https://github.com/advayc/focus.git", branch: "main"

  depends_on "rust"
  depends_on macos: :ventura

  def install
    system "cargo", "build", "--release", "--locked", "--manifest-path", "blocker/Cargo.toml"

    app = prefix/"Focus.app"
    (app/"Contents/MacOS").mkpath
    (app/"Contents/Resources").mkpath
    cp "helper/Info.plist", app/"Contents/Info.plist"
    cp "helper/SelfControlIcon.icns", app/"Contents/Resources/SelfControlIcon.icns"
    cp "blocker/target/release/focus-block", app/"Contents/MacOS/focus-block"

    sources = Dir["helper/*.swift"]
    system "swiftc", "-O", "-whole-module-optimization", *sources,
           "-o", app/"Contents/MacOS/Focus",
           "-framework", "SwiftUI",
           "-framework", "AppKit",
           "-framework", "ApplicationServices",
           "-framework", "LocalAuthentication",
           "-framework", "IOKit",
           "-framework", "AuthenticationServices",
           "-framework", "Security",
           "-framework", "UniformTypeIdentifiers"
    chmod 0755, app/"Contents/MacOS/focus-block"
    system "codesign", "--force", "--deep", "--sign", "-", app
  end

  service do
    run [opt_prefix/"Focus.app/Contents/MacOS/Focus", "--background"]
    keep_alive true
    log_path var/"log/focus.log"
    error_log_path var/"log/focus.log"
  end

  test do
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
