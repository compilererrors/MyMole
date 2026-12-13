cask "mymole" do
  version "1.1,64"
  sha256 "f955e1bdf24389b0e47cfa08c6ac926144f7c5ce50d2b7395d6a3784be04a375"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.1-build64/MyMole-1.1-build64-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
