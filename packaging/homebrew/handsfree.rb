# Homebrew cask template, filled at release: the Release workflow sets `version`
# and `sha256` (the SHA-256 of Handsfree-macOS.dmg as listed in SHA256SUMS) and
# attaches the filled handsfree.rb to the release. The zero placeholder below
# never matches a real download, so an unfilled cask fails closed.
cask "handsfree" do
  version "0.0.0"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/walidboulanouar/freefall/releases/download/v#{version}/Handsfree-macOS.dmg",
      verified: "github.com/walidboulanouar/freefall/"
  name "Handsfree"
  desc "Open-source voice and screen agent that clicks and types in your apps"
  homepage "https://handsfree.run/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on arch: :arm64
  depends_on macos: ">= :sonoma"

  app "Handsfree.app"

  zap trash: [
    "~/.config/handsfree",
    "~/.handsfree",
    "~/Library/Application Support/Handsfree",
    "~/Library/Logs/Handsfree",
    "~/Library/Preferences/ai.handsfree.app.plist",
  ]

  caveats <<~EOS
    Handsfree is not notarized yet. The first time you open it, macOS blocks it:
    open System Settings > Privacy & Security and click Open Anyway.
  EOS
end
