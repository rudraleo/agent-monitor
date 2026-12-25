// Shows what the app's own command line reports. Only reads, and sends nothing anywhere.
const vscode = require('vscode')
const { execFile } = require('child_process')
const fs = require('fs')
const os = require('os')
const path = require('path')

const app = () =>
  [vscode.workspace.getConfiguration('agentMonitor').get('app'), '/Applications/Agent Monitor.app', path.join(os.homedir(), 'Applications/Agent Monitor.app'), __dirname && path.join(__dirname, '../../build/Agent Monitor.app')]
    .find(p => p && fs.existsSync(path.join(p, 'Contents/MacOS/agentmon')))

const report = (...args) =>
  new Promise((resolve, reject) => {
    const a = app()
    if (!a) return reject(new Error('Agent Monitor.app was not found. Set where it is in Settings.'))
    execFile(path.join(a, 'Contents/MacOS/agentmon'), [...args, '--json'], { timeout: 20000, maxBuffer: 1 << 24 }, (e, out, err) => {
      if (e) return reject(new Error(err.trim() || e.message))
      try { resolve(JSON.parse(out)) } catch (x) { reject(x) }
    })
  })

const money = v => (v == null ? 'No price' : '$' + v.toFixed(2))
const compact = v => Intl.NumberFormat('en', { notation: 'compact', maximumSignificantDigits: 3 }).format(v)
const ago = t => {
  const m = Math.max(0, Math.round((Date.now() - new Date(t)) / 60000))
  return m < 1 ? 'now' : m < 60 ? `${m} min ago` : m < 1440 ? `${Math.floor(m / 60)} h ago` : `${Math.floor(m / 1440)} d ago`
}
const item = (label, description, icon, tooltip) => {
  const i = new vscode.TreeItem(label)
  i.description = description
  if (icon) i.iconPath = new vscode.ThemeIcon(icon)
  i.tooltip = tooltip
  return i
}

const views = {
  today: async () => {
    const [o] = await report('overview', '--days', '1')
    return [
      item(money(o.cost_usd), 'at API prices', 'credit-card', `${money(o.api_charges_usd)} charged, ${money(o.covered_by_plan_usd)} covered by a plan`),
      item(compact(o.tokens), 'tokens', 'symbol-number'),
      item(compact(o.tool_calls), `tool calls, ${o.failed_calls} failed`, 'tools'),
      item(String(o.health), 'health out of 100', 'heart'),
    ]
  },
  sessions: async () =>
    (await report('sessions', '--days', '7', '--limit', '30')).map(s =>
      item(s.title, `${ago(s.last_active)} · ${money(s.cost_usd)}`, 'comment-discussion', `${s.agent} in ${s.project}\n${s.model}\n${s.tool_calls} calls, ${s.failed_calls} failed`)),
  alerts: async () => {
    const all = await report('alerts', '--limit', '20')
    return all.length ? all.map(a => item(a.alert, ago(a.time), a.seen ? 'bell' : 'bell-dot', a.detail)) : [item('No alerts')]
  },
}

class Tree {
  constructor(load) {
    this.load = load
    this.changed = new vscode.EventEmitter()
    this.onDidChangeTreeData = this.changed.event
  }
  getTreeItem(i) { return i }
  async getChildren(i) {
    if (i) return []
    try { return await this.load() } catch (e) { return [item(e.message, '', 'warning', e.message)] }
  }
}

exports.activate = context => {
  const trees = Object.entries(views).map(([id, load]) => {
    const tree = new Tree(load)
    return { tree, view: vscode.window.createTreeView('agentMonitor.' + id, { treeDataProvider: tree }) }
  })
  const refresh = force => trees.forEach(t => (force || t.view.visible) && t.tree.changed.fire())
  const timer = setInterval(() => refresh(false), 30000)
  context.subscriptions.push(
    ...trees.map(t => t.view),
    { dispose: () => clearInterval(timer) },
    vscode.commands.registerCommand('agentMonitor.refresh', () => refresh(true)),
    vscode.commands.registerCommand('agentMonitor.open', () => {
      const a = app()
      if (a) execFile('/usr/bin/open', [a])
      else vscode.window.showErrorMessage('Agent Monitor.app was not found.')
    }))
}
exports.deactivate = () => {}
