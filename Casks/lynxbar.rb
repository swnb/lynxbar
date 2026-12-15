cask "lynxbar" do
  version "0.3.5"
  sha256 "f252f1e372de648e8110f38e48c5c8f160ba6b37dd57550e625a3528ab171203"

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

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-cr", "#{appdir}/LynxBar.app"]
  end

  uninstall quit: "com.swnb.LynxBar"

  zap trash: [
    "~/Library/Application Support/LynxBar",
    "~/Library/Preferences/com.swnb.LynxBar.plist",
  ]
end
