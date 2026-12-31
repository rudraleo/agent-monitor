cask "agent-monitor" do
  version "0.3.0"
  sha256 "5cd05a3d5bdf7dc1d0b4aa244ab17354a895591857d97a011d7aa572ea21e6de"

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
