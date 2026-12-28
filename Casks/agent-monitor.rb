cask "agent-monitor" do
  version "0.1.0"
  sha256 "117988e7a48148e682c5f9e5df5e994bef6757eb61aadb2a64c6325c7f9868a0"

  url "https://github.com/rudraleo/agent-monitor/releases/download/v#{version}/Agent-Monitor-#{version}.dmg"
  name "Agent Monitor"
  desc "Shows what AI coding agents are doing, with their tokens, cost and resource use"
  homepage "https://github.com/rudraleo/agent-monitor"

  depends_on macos: :tahoe

  app "Agent Monitor.app"
  binary "#{appdir}/Agent Monitor.app/Contents/MacOS/agentmon"

  uninstall quit: "local.agentmonitor"

  zap trash: [
    "~/Library/Application Support/AgentMonitor",
    "~/Library/Preferences/local.agentmonitor.plist",
  ]
end
