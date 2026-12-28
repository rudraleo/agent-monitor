#!/usr/bin/env bash
# Packs Extras/vscode as build/agent-monitor.vsix, for VS Code and editors built on it.
# Install it with "Extensions: Install from VSIX…" in the editor.
set -euo pipefail
cd "$(dirname "$0")/.."
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/extension" build
cp Extras/vscode/{package.json,extension.js,icon.svg} "$WORK/extension/"
VERSION="$(plutil -extract version raw -o - Extras/vscode/package.json)"
cat > "$WORK/[Content_Types].xml" <<X
<?xml version="1.0" encoding="utf-8"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="json" ContentType="application/json"/><Default Extension="js" ContentType="application/javascript"/><Default Extension="svg" ContentType="image/svg+xml"/><Default Extension="vsixmanifest" ContentType="text/xml"/></Types>
X
cat > "$WORK/extension.vsixmanifest" <<X
<?xml version="1.0" encoding="utf-8"?>
<PackageManifest Version="2.0.0" xmlns="http://schemas.microsoft.com/developer/vsx-schema/2011">
<Metadata><Identity Language="en-US" Id="agent-monitor" Version="$VERSION" Publisher="rudraleo"/><DisplayName>Agent Monitor</DisplayName><Description xml:space="preserve">Your AI agents in the sidebar.</Description>
<Properties><Property Id="Microsoft.VisualStudio.Code.Engine" Value="^1.90.0"/><Property Id="Microsoft.VisualStudio.Code.ExtensionKind" Value="ui"/></Properties></Metadata>
<Installation><InstallationTarget Id="Microsoft.VisualStudio.Code"/></Installation><Dependencies/>
<Assets><Asset Type="Microsoft.VisualStudio.Code.Manifest" Path="extension/package.json" Addressable="true"/></Assets></PackageManifest>
X
rm -f build/agent-monitor.vsix
(cd "$WORK" && zip -qr - .) > build/agent-monitor.vsix
echo "Built build/agent-monitor.vsix"
