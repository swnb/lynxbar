cask "lynxbar" do
  version "0.3.1"
  sha256 "fe41cb7542ec4d88e1da8e8e8970862e6f98d7037cf8a2d6ac1b0f52230076e1"

  url "https://github.com/swnb/lynxbar/releases/download/v#{version}/LynxBar-#{version}-universal-unsigned.dmg"
  name "LynxBar"
  desc "Native, privacy-first macOS menu bar system monitor and AI quota tracker"
  homepage "https://github.com/swnb/lynxbar"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"

  app "LynxBar.app"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-cr", "#{appdir}/LynxBar.app"]
  end

  zap trash: [
    "~/Library/Application Support/LynxBar",
    "~/Library/Preferences/com.swnb.LynxBar.plist",
  ]
end
