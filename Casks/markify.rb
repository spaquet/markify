cask "markify" do
  arch arm: "as", intel: "intel"

  version "2.5.11"
  sha256 arm:   "9ec429a05991979d153722e9cf77399f8ad0ef787d46a9439fdd1bbbdd106605",
         intel: "cdf4167d5aa95ad88cc69e8862fad11fdd038467d778a99f954048cbba2c304c"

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
