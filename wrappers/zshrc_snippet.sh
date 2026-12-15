# ==============================================================================
# Nukero Shell Integration Snippet
# Add to your ~/.zshrc or ~/.bashrc:
#   source "/path/to/nukero/wrappers/zshrc_snippet.sh"
# ==============================================================================

if command -v nukero &>/dev/null; then
    # Automatic protection for sensitive AI / cloud developer tools
    alias claude='nukero run claude'
    alias codex='nukero run codex'
    alias vpn-shell='nukero shell'
    alias vpn-status='nukero status'
    alias vpn-test='nukero test'
    alias vpn-watch='nukero watch'
fi
