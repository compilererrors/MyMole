cask "mymole" do
  version "1.0,59"
  sha256 "f96b63d9d820c8182a5c16977f7266024f66de5b253e964583b8029f3de1b063"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.0-build59/MyMole-1.0-build59-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
