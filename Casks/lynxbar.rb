cask "lynxbar" do
  version "0.3.6"
  sha256 "54bb5be4f22ab61fe09a7053ca22042ea028dd758cbcf3c8c823679d7c0d8347"

  url "https://github.com/swnb/lynxbar/releases/download/v#{version}/LynxBar-#{version}-universal-unsigned.dmg"
  name "LynxBar"
  desc "Native, privacy-first macOS menu bar system monitor and AI quota tracker"
  homepage "https://github.com/swnb/lynxbar"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sonoma

  app "LynxBar.app"

  postflight_steps do
    run "/usr/bin/xattr",
        args: ["-cr", "{{appdir}}/LynxBar.app"]
  end

  uninstall quit: "com.swnb.LynxBar"

  zap trash: [
    "~/Library/Application Support/LynxBar",
    "~/Library/Preferences/com.swnb.LynxBar.plist",
  ]
end
