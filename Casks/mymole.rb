cask "mymole" do
  version "1.0,58"
  sha256 "e45bc85dc51c5c98b89d2dd3047ba87eb0bc27db8b7c615c27d53694c9f3d7f9"

  url "https://github.com/compilererrors/MyMole/releases/download/v1.0-build58/MyMole-1.0-build58-macOS-arm64.zip"
  name "MyMole"
  desc "Disk usage analyzer, app uninstaller, and system activity monitor"
  homepage "https://github.com/compilererrors/MyMole"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "MyMole.app"
end
