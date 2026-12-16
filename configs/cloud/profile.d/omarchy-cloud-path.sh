# shellcheck shell=sh
# Ensure Omarchy tools (including gliff-server helpers) are on PATH.
case ":$PATH:" in
  *:/usr/share/omarchy/bin:*) ;;
  *) export PATH="$PATH:/usr/share/omarchy/bin" ;;
esac
