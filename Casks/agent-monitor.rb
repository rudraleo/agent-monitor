cask "agent-monitor" do
  version "0.1.1"
  sha256 "146552d9d533055a9a27e6caaa1fd5b6529e02b81e4327685f87dfc5467f7592"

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
