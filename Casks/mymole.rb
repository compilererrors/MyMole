cask "mymole" do
  version "1.0,65"
  sha256 "6cfe39a71cbe186daf91c07228a5b907c962ff253daf6b14a4e289d3e9caa406"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.0-build65/MyMole-1.0-build65-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
