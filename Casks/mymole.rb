cask "mymole" do
  version "1.0,62"
  sha256 "5bc70710ccda2946d863fb62ddefa2615a14f66461bd479c09b8207c80e3ccd3"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.0-build62/MyMole-1.0-build62-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
