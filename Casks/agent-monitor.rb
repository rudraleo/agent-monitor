cask "agent-monitor" do
  version "0.2.0"
  sha256 "6ecaf8b22e946f251fdbdc62922ae0c7e95a56739fd3b5f2ba2282a14a53b4f8"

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
