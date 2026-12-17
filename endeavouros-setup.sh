#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

###########################################################
# EndeavourOS / Arch setup script
###########################################################

echo "==== Updating system ===="
sudo pacman -Syu --noconfirm

echo "==== Installing base tools ===="
sudo pacman -S --noconfirm --needed \
  base-devel curl wget gnupg ca-certificates unzip clang pkgconf git github-cli \
  git-delta tailscale fzf doxx zoxide \
  sway waybar wofi foot mako swaylock swayidle xorg-xwayland \
  wl-clipboard pipewire pipewire-pulse wireplumber pulsemixer \
  xdg-desktop-portal xdg-desktop-portal-gtk xdg-desktop-portal-wlr \
  bluez bluez-utils network-manager-applet pulsemixer stow rclone \
  grim slurp satty task swaybg uv bun

###########################################################
# GitHub CLI auth — must happen BEFORE the dotfiles clone
# because dotfiles is a private repo. `gh auth login` wires
# `gh auth git-credential` as the git credential helper, so
# subsequent https clones of private repos succeed.
###########################################################
echo "==== GitHub CLI Authentication ===="
if ! gh auth status >/dev/null 2>&1; then
  echo "Authenticate now — required for private dotfiles clone + lazyorc/lazyfleet."
  gh auth login --git-protocol https --hostname github.com
fi
gh auth setup-git
if ! gh auth status 2>&1 | grep -q 'read:packages'; then
  gh auth refresh -s read:packages
fi

if ! grep -q '^fs.inotify.max_user_watches=' /etc/sysctl.conf; then
  echo fs.inotify.max_user_watches=524288 | sudo tee -a /etc/sysctl.conf && sudo sysctl -p
fi
if ! grep -q '^fs.inotify.max_user_instances=' /etc/sysctl.conf; then
  echo fs.inotify.max_user_instances=1024 | sudo tee -a /etc/sysctl.conf && sudo sysctl -p
fi

###########################################################
# System config drop-ins (/etc/*)
#
# Source-of-truth files live under $SCRIPT_DIR/etc and mirror
# the real /etc tree. Add new files there and re-run
# apply-etc.sh (or this script) to install them.
###########################################################
echo "==== Installing /etc drop-ins ===="
bash "$SCRIPT_DIR/apply-etc.sh"

###########################################################
# Repo clones (dotfiles, Superpowers skills, .triage, tmux plugins)
#
# Lives in clone-repos.sh so a fresh OS install is one
# `bash clone-repos.sh` away from being personalised. Must
# run AFTER `gh auth login` above (private dotfiles repo)
# and BEFORE stow below (stow needs target dirs cloned).
###########################################################
echo "==== Cloning repos ===="
bash "$SCRIPT_DIR/clone-repos.sh"

echo "==== Clearing default configs that conflict with stow ===="
# sway/foot/ghostty/mako/nvim auto-create config dirs on first launch; clear
# them so stow can take over. Also drop the stale per-tool config
# files at $HOME root. Skip anything already symlinked (re-run safe).
for d in ~/.config/sway ~/.config/mako ~/.config/foot ~/.config/ghostty \
  ~/.config/nvim ~/.config/tmuxinator \
  ~/.config/gtk-3.0 ~/.config/gtk-4.0; do
  [ -L "$d" ] || rm -rf "$d"
done
for f in ~/.zshrc ~/.tmux.conf ~/.taskrc; do
  [ -L "$f" ] || rm -f "$f"
done

echo "==== Installing Bugwarrior and stowing task configuration ===="
# Migrate an existing inline ClickUp key outside dotfiles before Stow sees it.
bash "$SCRIPT_DIR/bugwarrior-setup.sh"

echo "==== Stowing dotfiles ===="
cd ~/dotfiles
stow --target="$HOME" --restow agents foot ghostty git gtk k9s lazydiff lazygit mako nvim opencode sway systemd tmux tmuxinator waybar zsh
stow --no-folding --target="$HOME" --restow claude
# ~/.codex holds Codex's own auth, sessions and caches, so only the tracked
# files are linked into it.
stow --no-folding --target="$HOME" --restow codex
# Thunderbird: register a fixed profile path before the first launch so the
# stowed user.js lands in the profile Thunderbird actually uses. Without an
# install lock, Thunderbird ignores Default=1 and creates its own
# <random>.default-release profile, so the lock is written too.
# FDC34C9F024745EB is Thunderbird's hash of its install directory
# /usr/lib/thunderbird; it is the same on every Arch install. Thunderbird
# rewrites both files itself, so they are generated here rather than stowed.
# --no-folding keeps the profile (mail, tokens, caches) out of the repo.
mkdir -p ~/.thunderbird/default
if [ ! -f ~/.thunderbird/profiles.ini ]; then
  printf '%s\n' '[Profile0]' 'Name=default' 'IsRelative=1' 'Path=default' \
    'Default=1' '' '[InstallFDC34C9F024745EB]' 'Default=default' 'Locked=1' \
    '' '[General]' 'StartWithLastProfile=1' 'Version=2' \
    > ~/.thunderbird/profiles.ini
  printf '%s\n' '[FDC34C9F024745EB]' 'Default=default' 'Locked=1' \
    > ~/.thunderbird/installs.ini
fi
stow --no-folding --target="$HOME" --restow thunderbird
cd -

echo "==== Setting dark color-scheme (dconf) ===="
gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark' || true
gsettings set org.gnome.desktop.interface gtk-theme 'Adwaita-dark' || true

###########################################################
# yay (AUR helper)
###########################################################
if ! command -v yay >/dev/null 2>&1; then
  echo "==== Installing yay (AUR helper) ===="
  TMP_YAY="/tmp/yay-build"
  rm -rf "$TMP_YAY"
  git clone https://aur.archlinux.org/yay.git "$TMP_YAY"
  (cd "$TMP_YAY" && makepkg -si --noconfirm)
  rm -rf "$TMP_YAY"
fi

###########################################################
# yay utils
###########################################################
echo "==== Installing yay utils ===="
yay -S --noconfirm --needed bluetuith wl-clip-persist xleak-bin sesh-bin wlctl-bin
# Ghostty is the default terminal (sway's $term). The nightly build, not Arch's
# extra/ghostty: nightly is the build verified to keep following clipboard
# changes made outside it, and Claude Code draws inline image thumbnails in it
# via the kitty graphics protocol (foot, the fallback, cannot show them). The
# AUR package repackages Ghostty's official nightly release from GitHub.
yay -S --noconfirm --needed ghostty-nightly-bin

###########################################################
# Golang
###########################################################
echo "==== Installing golang ===="
sudo pacman -S --noconfirm --needed go

###########################################################
# .NET SDK
# Host SDK powers nvim LSP (Roslyn) navigation/analysis across all repos.
# Latest SDK builds older target frameworks (net7-net10); most repos' global.json
# use rollForward: latestMajor so they roll up to it. Repos whose host and dev
# container share bin/obj pin their container's SDK instead (Assets: 9.0), so
# that SDK is installed too. Dev containers still own run/debug per project's
# dotnet version. aspnet-runtime for web projects.
###########################################################
echo "==== Installing .NET SDK ===="
sudo pacman -S --noconfirm --needed dotnet-sdk dotnet-sdk-9.0 aspnet-runtime

###########################################################
# Node.js + npm
###########################################################
echo "==== Installing Node.js + npm ===="
sudo pacman -S --noconfirm --needed nodejs npm

###########################################################
# Bun
###########################################################
echo "==== Installing Bun ===="
curl -fsSL https://bun.com/install | bash

###########################################################
# Neovim
###########################################################
echo "==== Installing Neovim ===="
sudo pacman -S --noconfirm --needed neovim

echo "==== Installing Nerd Fonts ===="
mkdir -p ~/.local/share/fonts

if [ ! -d ~/.local/share/fonts/JetBrainsMono ] || [ -z "$(ls -A ~/.local/share/fonts/JetBrainsMono 2>/dev/null)" ]; then
  JBM_TEMP="/tmp/JetBrainsMono.zip"
  curl -fLo "$JBM_TEMP" https://github.com/ryanoasis/nerd-fonts/releases/download/v3.3.0/JetBrainsMono.zip
  mkdir -p ~/.local/share/fonts/JetBrainsMono
  unzip -o "$JBM_TEMP" -d ~/.local/share/fonts/JetBrainsMono
  rm "$JBM_TEMP"
fi

if ! ls ~/.local/share/fonts/SymbolsNerdFont*.ttf >/dev/null 2>&1; then
  NFS_TEMP="/tmp/NerdFontsSymbolsOnly.zip"
  curl -fLo "$NFS_TEMP" https://github.com/ryanoasis/nerd-fonts/releases/download/v3.3.0/NerdFontsSymbolsOnly.zip
  unzip -o "$NFS_TEMP" -d ~/.local/share/fonts
  rm "$NFS_TEMP"
fi

fc-cache -fv

echo "==== Configuring fontconfig for Nerd Font icons ===="
mkdir -p ~/.config/fontconfig
cat >~/.config/fontconfig/fonts.conf <<'FONTCONF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <!-- Prepend Nerd Font symbols to all font fallback chains -->
  <match target="pattern">
    <edit name="family" mode="prepend">
      <string>Symbols Nerd Font</string>
    </edit>
  </match>

  <!-- Reject CJK fonts for Private Use Area codepoints used by Nerd Fonts -->
  <selectfont>
    <rejectfont>
      <glob>*CJK*</glob>
    </rejectfont>
  </selectfont>
</fontconfig>
FONTCONF

echo "==== Installing tree-sitter-cli (via Rust) ===="
if ! command -v cargo >/dev/null 2>&1; then
  echo "Installing Rust (rustup)"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
  source "$HOME/.cargo/env"
fi
if ! grep -q '\.cargo/env' "$HOME/.zshrc"; then
  echo '. "$HOME/.cargo/env"' >>"$HOME/.zshrc"
fi
cargo install tree-sitter-cli || true

###########################################################
# ZSH + Oh My Zsh
###########################################################
echo "==== Installing Zsh ===="
sudo pacman -S --noconfirm --needed zsh

ZSH_PATH=$(which zsh)
if [ "$SHELL" != "$ZSH_PATH" ]; then
  echo "Setting Zsh as default shell"
  chsh -s "$ZSH_PATH"
fi

echo "==== Installing Oh My Zsh ===="
if [ ! -d "$HOME/.oh-my-zsh" ]; then
  RUNZSH=no KEEP_ZSHRC=yes \
    sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"
fi

# KEEP_ZSHRC=yes above means the OMZ installer didn't touch ~/.zshrc.
# The oh-my-zsh sourcing/theme and the EDITOR/VISUAL exports all live in
# the stowed ~/.zshrc (zsh dotfiles package).

###########################################################
# tmux + tmuxinator
###########################################################
echo "==== Installing tmux ===="
sudo pacman -S --noconfirm --needed tmux ruby ruby-erb

gem install --user-install tmuxinator

# agent-of-empires (tmux agentator)
curl -fsSL https://raw.githubusercontent.com/agent-of-empires/agent-of-empires/main/scripts/install.sh | bash

# tmuxinator installs into the user gem bindir (e.g. ~/.local/share/gem/ruby/3.4.0/bin),
# which isn't on PATH by default. The gem bindir PATH export and the `mux`
# alias both live in the stowed ~/.zshrc (zsh dotfiles package).

# tmux plugin repos (tpm, tmux-yank) are cloned in clone-repos.sh.

###########################################################
# Chrome
###########################################################
echo "==== Installing Google Chrome ===="
yay -S --noconfirm --needed google-chrome

###########################################################
# Docker
###########################################################
echo "==== Installing Docker ===="
sudo pacman -S --noconfirm --needed docker docker-buildx docker-compose
sudo systemctl enable --now docker
sudo usermod -aG docker "$USER"

###########################################################
# earlyoom (userspace OOM killer)
#
# Safety net for swap-thrash freezes: host Roslyn LSP loading a full solution
# on top of a running devcontainer can exhaust RAM. With no OOM daemon the
# kernel thrashes swap indefinitely and only a hard reboot recovers. earlyoom
# SIGTERMs the biggest hog first. Thresholds + avoid/prefer lists live in
# etc/default/earlyoom (installed by apply-etc.sh); pairs with vm.swappiness=10
# (etc/sysctl.d/99-memory.conf, also applied by apply-etc.sh).
###########################################################
echo "==== Installing earlyoom ===="
sudo pacman -S --noconfirm --needed earlyoom
sudo systemctl enable --now earlyoom
# Re-run safe: pick up any edits to /etc/default/earlyoom (enable --now is a
# no-op on an already-running unit and would not reload changed args).
sudo systemctl restart earlyoom

###########################################################
# Lazydocker
###########################################################
echo "==== Installing Lazydocker ===="
if ! command -v lazydocker >/dev/null 2>&1; then
  LAZYDOCKER_VERSION=$(curl -s https://api.github.com/repos/jesseduffield/lazydocker/releases/latest | grep tag_name | cut -d '"' -f4)
  curl -L "https://github.com/jesseduffield/lazydocker/releases/download/${LAZYDOCKER_VERSION}/lazydocker_${LAZYDOCKER_VERSION#v}_Linux_x86_64.tar.gz" -o lazydocker.tar.gz
  sudo tar -xzvf lazydocker.tar.gz -C /usr/local/bin lazydocker
  rm lazydocker.tar.gz
fi

###########################################################
# kubectl
###########################################################
echo "==== Installing kubectl ===="
sudo pacman -S --noconfirm --needed kubectl

###########################################################
# helm
###########################################################
echo "==== Installing helm ===="
sudo pacman -S --noconfirm --needed helm

###########################################################
# k9s
###########################################################
echo "==== Installing k9s ===="
sudo pacman -S --noconfirm --needed k9s

###########################################################
# Flux CLI
###########################################################
echo "==== Installing Flux CLI ===="
if ! command -v flux >/dev/null 2>&1; then
  curl -s https://fluxcd.io/install.sh | sudo bash
fi

echo "==== Installing Flux k9s Plugin ===="
mkdir -p ~/.config/k9s/plugins/
curl https://raw.githubusercontent.com/derailed/k9s/refs/heads/master/plugins/flux.yaml -o ~/.config/k9s/plugins/flux.yaml

###########################################################
# Bottom (btm)
###########################################################
echo "==== Installing Bottom (btm) ===="
sudo pacman -S --noconfirm --needed bottom

###########################################################
# Secret Service keyring
#
# gnome-keyring = Secret Service daemon (no GNOME DE required).
# seahorse = GUI to inspect/rename keyrings.
# PAM auto-unlock wired via etc/pam.d/login (applied by
# apply-etc.sh). Set the keyring password equal to the login
# password so it unlocks silently every login.
###########################################################
echo "==== Installing GNOME keyring ===="
sudo pacman -S --noconfirm --needed gnome-keyring seahorse libsecret

###########################################################
# Email: Thunderbird
#
# Microsoft 365 work mail uses the Microsoft Graph account type;
# Exchange Online blocks EWS for third-party clients. Gmail and
# Hotmail use IMAP with OAuth2 sign-in. Thunderbird does not sync
# Microsoft 365 calendar or contacts yet; use Outlook on the web.
# Profile and stowed user.js are set up in the stow step above.
###########################################################
echo "==== Installing Thunderbird ===="
sudo pacman -S --noconfirm --needed thunderbird
xdg-mime default org.mozilla.Thunderbird.desktop x-scheme-handler/mailto

###########################################################
# LazyGit
###########################################################
echo "==== Installing LazyGit ===="
sudo pacman -S --noconfirm --needed lazygit

###########################################################
# Tig
###########################################################
sudo pacman -S --noconfirm --needed tig

###########################################################
# yazi (terminal file manager)
###########################################################
echo "==== Installing yazi ===="
# yazi core + previewer deps:
#   resvg: SVG (yazi's svg previewer calls the `resvg` CLI, not rsvg-convert).
#   ttf-jetbrains-mono-nerd: satisfies yazi's nerd-fonts group dep non-interactively
#     (matches the terminal font choice).
#   jq/p7zip/zoxide: yazi optdeps for json/archive previewers + cd-history.
#   chafa: terminal image rendering support.
#   ffmpegthumbnailer/imagemagick/poppler/mediainfo/bat: thumbnailers + viewers
#     yazi uses for video/raster/PDF/media-info/syntax-highlighted text.
#   atool: archive listing fallback.
sudo pacman -S --noconfirm --needed \
  yazi \
  resvg \
  ttf-jetbrains-mono-nerd \
  jq \
  p7zip \
  zoxide \
  chafa \
  ffmpegthumbnailer \
  poppler \
  imagemagick \
  mediainfo \
  bat \
  atool

# The yazi cd-on-quit `y()` wrapper lives in the stowed ~/.zshrc (zsh
# dotfiles package): https://yazi-rs.github.io/docs/quick-start#shell-wrapper

###########################################################
# Beekeeper Studio
###########################################################
echo "==== Installing Beekeeper Studio ===="
yay -S --noconfirm --needed beekeeper-studio-bin

###########################################################
# Remmina
###########################################################
echo "==== Installing Remmina ===="
sudo pacman -S --noconfirm --needed remmina freerdp libvncserver

###########################################################
# LibreOffice
###########################################################
echo "==== Installing LibreOffice ===="
sudo pacman -S --noconfirm --needed libreoffice-fresh

###########################################################
# Azure CLI
###########################################################
echo "==== Installing Azure CLI ===="
yay -S --noconfirm --needed azure-cli

###########################################################
# Gonzo (log viewer) -- gonzofk fork
###########################################################
echo "==== Installing gonzofk ===="
mkdir -p ~/.local/bin
gh release download --repo alex-irvine/gonzo \
  --pattern 'gonzofk-linux-amd64' \
  --output ~/.local/bin/gonzofk \
  --clobber
chmod +x ~/.local/bin/gonzofk

###########################################################
# logcli (Grafana Loki CLI)
###########################################################
echo "==== Installing logcli ===="
if ! command -v logcli >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/logcli" ]; then
  LOGCLI_VERSION=$(curl -s https://api.github.com/repos/grafana/loki/releases/latest | grep '"tag_name"' | cut -d '"' -f4)
  mkdir -p ~/.local/bin
  curl -L "https://github.com/grafana/loki/releases/download/${LOGCLI_VERSION}/logcli-linux-amd64.zip" -o /tmp/logcli-linux-amd64.zip
  unzip -o /tmp/logcli-linux-amd64.zip -d /tmp
  chmod +x /tmp/logcli-linux-amd64
  mv /tmp/logcli-linux-amd64 ~/.local/bin/logcli
  rm /tmp/logcli-linux-amd64.zip
fi

# logcli zsh autocompletion is wired up in the stowed ~/.zshrc (zsh dotfiles package).

echo "==== Configuring Gonzo for Serilog ===="
mkdir -p ~/.config/gonzo/formats
cat >~/.config/gonzo/formats/serilog.yaml <<'EOF'
name: serilog
description: Serilog compact JSON format (RenderedCompactJsonFormatter)
type: json

mapping:
  timestamp:
    field: "@t"
    time_format: "2006-01-02T15:04:05.9999999Z07:00"

  severity:
    field: "@l"
    default: "INFO"

  body:
    field: "@m"

  exception:
    field: "@x"

  auto_map_remaining: true
EOF

cat >~/.config/gonzo/formats/serilog-console.yaml <<'EOF'
name: serilog-console
description: Serilog console output with JSON properties
type: text

pattern:
  use_regex: true
  main: '^\s*\[(?P<timestamp>\d{2}:\d{2}:\d{2})\s+(?P<level>\w+)\]\s+(?P<message>.*?)(?:\s+(\{.*\}))?$'

mapping:
  timestamp:
    field: timestamp
    time_format: "15:04:05"

  severity:
    field: level
    transform: uppercase
    default: "INFO"

  body:
    field: message
EOF

###########################################################
# Better Stack CLI
#
# Installed with Better Stack's own installer from betterstack.sh. It downloads
# the latest release for this machine, checks the archive against that
# release's SHA256SUMS and puts `betterstack` in ~/.local/bin. After that the
# CLI updates itself with `betterstack update`, so re-runs skip the install.
#
# BETTERSTACK_NO_MODIFY_PATH=1 stops the installer appending a PATH line to
# ~/.zshrc, ~/.bashrc and ~/.profile. ~/.zshrc is a symlink into ~/dotfiles,
# so the line would land in the repo; the stowed ~/.zshrc already puts
# ~/.local/bin on PATH.
#
# Sign-in opens the browser and saves the session in ~/.config/betterstack.
# It is skipped when `whoami` already succeeds. A failed sign-in does not stop
# the rest of setup; run `betterstack signin` later.
###########################################################
echo "==== Installing Better Stack CLI ===="
if [ ! -x "$HOME/.local/bin/betterstack" ]; then
  betterstack_installer="$(mktemp)"
  curl -fsSL https://betterstack.sh -o "$betterstack_installer"
  BETTERSTACK_NO_MODIFY_PATH=1 sh "$betterstack_installer"
  rm -f "$betterstack_installer"
fi

echo "==== Signing in to Better Stack CLI ===="
if ! "$HOME/.local/bin/betterstack" whoami --non-interactive >/dev/null 2>&1; then
  "$HOME/.local/bin/betterstack" signin ||
    echo "Better Stack sign-in did not finish; run 'betterstack signin' later."
fi

###########################################################
# yq (YAML processor)
###########################################################
echo "==== Installing yq ===="
sudo pacman -S --noconfirm --needed go-yq

###########################################################
# air (Go live-reloader)
###########################################################
echo "==== Installing air ===="
go install github.com/air-verse/air@latest

###########################################################
# datascopesystems private releases
# (gh auth + read:packages scope handled at top of script)
###########################################################
echo "==== Installing lazyorc ===="
mkdir -p ~/.local/bin
gh release download --repo datascopesystems/lazyorc \
  --pattern 'lazyorc-linux-amd64' \
  --output ~/.local/bin/lazyorc \
  --clobber
chmod +x ~/.local/bin/lazyorc

echo "==== Installing lazyfleet ===="
gh release download --repo datascopesystems/lazyfleet \
  --pattern 'lazyfleet-linux-amd64' \
  --output ~/.local/bin/lazyfleet \
  --clobber
chmod +x ~/.local/bin/lazyfleet

echo "==== Installing lazydiff ===="
gh release download --repo alex-irvine/lazydiff \
  --pattern 'lazydiff-linux-amd64' \
  --output ~/.local/bin/lazydiff \
  --clobber
chmod +x ~/.local/bin/lazydiff

# The ~/.local/bin PATH export, the lzo/lzf/lzdiff aliases, and the
# `exec sway` login hook all live in the stowed ~/.zshrc (zsh dotfiles
# package), so nothing is appended here.

###########################################################
# Claude Code (CLI + hooks + plugins)
###########################################################
echo "==== Running claude-setup.sh ===="
bash "$SCRIPT_DIR/claude-setup.sh"

###########################################################
# graphify (knowledge-graph backend for the graph-scout agent)
#
# Backs the graph-scout subagent in dotfiles (claude + opencode). graphify
# turns a repo into a queryable graph of call/import/inherit edges; the agent
# queries it over MCP instead of grepping. See dotfiles CLAUDE.md
# "Repository Structure Questions".
#
# Pinned: graphify is pre-1.0 (Apache-2.0, single dominant maintainer) and its
# extraction output is not stable across releases, so the version here must
# match the one pinned in a repo's .github/workflows/graphify.yml or a
# CI-built graph will not match a locally built one. Bump both together.
#
# Installed with `uv tool install`, so its ~35 tree-sitter grammars live in an
# isolated venv and never touch the system Python. Extras:
#   mcp     the stdio server the graph-scout launcher execs
#   leiden  community detection (subsystem boundaries)
#   sql     tree-sitter-sql, needed for .sql files in PrimaVeraWS
#
# No LLM backend is configured on purpose: graph-scout builds run --code-only,
# which is local deterministic AST parsing with no API key and no network, so
# a build costs nothing and sends no source anywhere.
###########################################################
echo "==== Installing graphify ===="
GRAPHIFY_VERSION=0.9.63
uv tool install --force "graphifyy[mcp,leiden,sql]==$GRAPHIFY_VERSION"

# Deliberately NOT running `graphify install`: it writes a ~41KB SKILL.md into
# ~/.claude/skills and appends a section to ~/.claude/CLAUDE.md, both outside
# stow and both duplicating the graph-scout agent that dotfiles already ships.
# The stowed launcher (graph-scout-mcp) is the only supported entry point.

###########################################################
# Ollama (local LLM runtime) + Qwen2.5-Coder
#
# Backs opencode's local provider (see dotfiles opencode.jsonc).
# CPU-only `ollama` pkg: this box is an iGPU-only Radeon 890M
# (gfx1150) — no dedicated VRAM, and LLM token-gen is memory-
# bandwidth bound, so iGPU+CPU share the same LPDDR5 bus and the
# iGPU buys little decode speedup for the ROCm setup pain. Revisit
# `ollama-rocm` + HSA_OVERRIDE_GFX_VERSION only if prefill on big
# contexts becomes the bottleneck.
#
# OLLAMA_KEEP_ALIVE (unload idle model, caps RAM) is set via the
# /etc drop-in at etc/systemd/system/ollama.service.d/override.conf,
# installed by apply-etc.sh near the top of this script.
###########################################################
echo "==== Installing Ollama ===="
sudo pacman -S --noconfirm --needed ollama
sudo systemctl enable --now ollama

echo "==== Pulling local models ===="
# All agentic-tuned (emit structured tool_calls → work in opencode's tool
# loop; qwen2.5-coder does NOT and was dropped). MoE variants (gpt-oss,
# qwen3-coder a3b) keep active params low → fast on this CPU-only box.
# Exposed in dotfiles opencode.jsonc.
#   gpt-oss:20b              ~14GB  MoE ~3.6B active  — daily driver
#   qwen3-coder:30b-a3b-q4   ~19GB  MoE 3B active     — heavy code, 256K ctx
#   devstral:24b             ~14GB  dense, agentic-coding tuned
for OLLAMA_MODEL in gpt-oss:20b qwen3-coder:30b-a3b-q4_K_M devstral:24b; do
  if ! ollama list 2>/dev/null | grep -q "$OLLAMA_MODEL"; then
    ollama pull "$OLLAMA_MODEL"
  fi
done

###########################################################
# Firecrawl credential (ensures FIRECRAWL_API_KEY/URL exist in ~/.hermes/.env).
# Runs before hermes-setup.sh, the one downstream consumer: Hermes reads the
# env file directly for its `web.backend: firecrawl` search path. The firecrawl
# CLI is not installed; agents reach Firecrawl through the Composio MCP behind
# an isolated provider child. Safe to run before Hermes is installed -- see
# firecrawl-setup.sh's own comments for why it can't clobber Hermes's env.
###########################################################
echo "==== Running firecrawl-setup.sh ===="
bash "$SCRIPT_DIR/firecrawl-setup.sh"

###########################################################
# opencode (AI coding agent)
###########################################################
echo "==== Running opencode-setup.sh ===="
bash "$SCRIPT_DIR/opencode-setup.sh"

###########################################################
# Codex (OpenAI coding agent)
#
# Rules, subagents, hooks, and isolated provider children
# come from the dotfiles `codex` package stowed above.
###########################################################
echo "==== Running codex-setup.sh ===="
bash "$SCRIPT_DIR/codex-setup.sh"

echo "==== Running hermes-setup.sh ===="
bash "$SCRIPT_DIR/hermes-setup.sh"

echo "==== Running agent-memory-setup.sh ===="
bash "$SCRIPT_DIR/agent-memory-setup.sh"

echo "==== Restowing Hermes config, skills, and persona ===="
cd ~/dotfiles
# Keep the target directory real so bundled/runtime skills can coexist with the
# authored Stow-managed skills and generated sidecars remain under $HOME.
stow --no-folding --target="$HOME" --restow hermes
cd -

echo "==== Installing hermes-bots runtime ===="
# Exposes bot executables and copies files that Hermes requires to be real.
if [ -x ~/Proj/hermes-bots/install.sh ]; then
  ~/Proj/hermes-bots/install.sh
else
  echo "ERROR: ~/Proj/hermes-bots/install.sh missing; run clone-repos.sh first" >&2
  exit 1
fi

###########################################################
# Hermes backup (systemd user timer)
#
# Persistent daily timer runs ~/.hermes/scripts/hermes-backup-gdrive.sh (a real
# file installed by hermes-bots/install.sh). Persistent=true catches up missed
# runs after suspend/resume — this laptop is usually suspended at the 03:00
# target, and hermes' own cron has no catch-up. Units are stowed from the
# dotfiles `systemd` package; here we ensure lingering + enable the timer.
# Runs after the restore step (in hermes-setup.sh) so a fresh empty snapshot
# cannot overwrite prior remote state before a restore.
###########################################################
echo "==== Hermes backup timer ===="
# User timers must run without an active login session (lid closed / suspended).
sudo loginctl enable-linger "$USER" || true
systemctl --user daemon-reload || true
systemctl --user enable --now hermes-backup.timer || true
systemctl --user list-timers hermes-backup.timer --all || true

###########################################################
# Automation watchdog (systemd user timer)
#
# Checks Hermes-cron jobs (~/.hermes/cron/jobs.json) and this repo's systemd
# --user timers (hermes-backup, production-error-tickets and itself) every 4h for
# vanished/failing/stale state, notifying locally via notify-send with a fix
# command already in the body. Exists because hermes-backup-gdrive's
# Hermes-cron job disappeared silently on 2026-07-21 with no signal in
# either direction — see
# docs/superpowers/specs/2026-07-27-automation-watchdog-design.md.
###########################################################
echo "==== Automation watchdog ===="
bash "$SCRIPT_DIR/automation-watchdog/install-automation-watchdog.sh"
systemctl --user list-timers automation-watchdog.timer --all || true

###########################################################
# Production error tickets (systemd user timer)
#
# Daily at 08:45 UTC (after the ClickUp MCP daily cap resets) runs
# `claude -p "/ticketing-production-errors"`: the dotfiles skill that turns the
# previous day's Collab Plan errors (Better Stack) and Clarity frustration into
# ClickUp bugs, once each. Persistent=true catches up after suspend. The
# service skips itself until ~/.local/bin/claude and ~/Proj/.triage/state
# exist, so it is safe before claude-setup.sh and clone-repos.sh have run.
# ERROR_TICKETS_MODE in ~/Proj/.triage/config.env picks dry-run or live.
###########################################################
echo "==== Production error tickets ===="
bash "$SCRIPT_DIR/production-error-tickets/install-production-error-tickets.sh"
systemctl --user list-timers production-error-tickets.timer --all || true

###########################################################
# Open Design daemon (systemd user service)
#
# open-design (yay -S --needed open-design, installed above by
# opencode-setup.sh) ships a local daemon + web UI that opencode's
# `open-design` MCP server proxies into (see
# opencode/.config/opencode/opencode.jsonc, command: `open-design mcp
# --daemon-url http://127.0.0.1:7456`). Left as a manually-backgrounded
# process it silently goes stale across package upgrades (old daemon still
# running old code) with zero crash visibility. Unit is stowed from the
# dotfiles `systemd` package; here we ensure it's enabled and (re)started so
# every reinstall/upgrade ends with a supervised, current-version daemon.
###########################################################
echo "==== Open Design daemon ===="
systemctl --user daemon-reload || true
systemctl --user enable --now open-design.service || true
systemctl --user status open-design.service --no-pager || true

###########################################################
# Downloads cleanup (systemd user timer)
#
# Review pages attached to ClickUp tickets open as downloads, so ~/Downloads
# keeps growing. A persistent daily timer deletes anything that arrived there
# more than 30 days ago. Units are stowed from the dotfiles `systemd` package
# above; here we only enable the timer.
###########################################################
echo "==== Downloads cleanup timer ===="
systemctl --user daemon-reload || true
systemctl --user enable --now downloads-cleanup.timer || true
systemctl --user list-timers downloads-cleanup.timer --all || true

if ! rclone listremotes 2>/dev/null | grep -qx "gdrive:"; then
  cat <<'RCLONE_HELP'
Hermes backup remote not configured yet. Run once after setup:
  rclone config
  rclone lsd gdrive:
Then restore any prior backup (this also enables the timer):
  ~/Proj/linux-setup/restore-hermes.sh
RCLONE_HELP
fi

###########################################################
# alarm CLI
###########################################################
echo "==== Installing alarm CLI ===="
bash "$SCRIPT_DIR/alarm/install-alarm.sh"

###########################################################
# VPN setup
###########################################################
echo "==== Running setup-tailscale.sh ===="
bash "$SCRIPT_DIR/setup-tailscale.sh" || {
  rc=$?
  if [ "$rc" -eq 10 ]; then
    echo "==== Tailscale manual login required; re-run setup-tailscale.sh after login ===="
  else
    exit "$rc"
  fi
}

echo "==== Running setup-vpn.sh ===="
bash "$SCRIPT_DIR/setup-vpn.sh"

echo "==== Setup complete! ===="
echo ""
echo "Restart required for Docker group changes to take effect."
echo "Press prefix + I in tmux to install plugins."
