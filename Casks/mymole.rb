cask "mymole" do
  version "1.0,61"
  sha256 "bca05d439339fa23b26b7e7945b43fac20fab9991b5b9f87a925607c79ee468f"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.0-build61/MyMole-1.0-build61-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
