cask "markify" do
  arch arm: "as", intel: "intel"

  version "2.5.12"
  sha256 arm:   "d3d196bd9dd9fa48d51366336090fa372729ae47ef1cbb14c382e98acfb95921",
         intel: "5acd65f583d5d047b5455c0cf9a80282b1d0780ddc98b0a39e75c8d1ff32e378"

  url "https://github.com/spaquet/markify/releases/download/v#{version}/markify-#{arch}.dmg"
  name "Markify"
  desc "Markdown editor with rendered and source lenses"
  homepage "https://spaquet.github.io/markify/"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sequoia

  app "Markify.app"

  caveats <<~EOS
    Markify is ad hoc signed and is not notarized by Apple.
    Homebrew preserves macOS quarantine; Gatekeeper may block first launch.
    If you trust this release, try opening Markify, then use System Settings >
    Privacy & Security > Open Anyway to approve this app individually.
    See https://support.apple.com/102445 for Apple's guidance.
  EOS
end
