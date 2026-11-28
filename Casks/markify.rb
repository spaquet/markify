cask "markify" do
  arch arm: "as", intel: "intel"

  version "2.5.14"
  sha256 arm:   "a6eb3c0ec1e555552dc3fa31641dd296b13671521fc784fd15f4998642410364",
         intel: "fd49c1ab6b9ef0651fe62700e65ba5c3670088d94ea5a09553f300035c41003e"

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
