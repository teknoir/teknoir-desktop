# shellcheck shell=sh
# Unified PATH and in-cluster kubeconfig for TeknoirBot shared desktop shells.
# Sourced by login shells (xfce4-terminal has command-login-shell=true) and
# read by the desk agent (`bash -lc 'env -0'`) for Coder and run_desktop tasks.

_teknoir_prepend_path() {
  case ":$PATH:" in
    *":$1:"*) ;;
    *) PATH="$1:$PATH" ;;
  esac
}

_teknoir_prepend_path "$HOME/.npm-global/bin"
_teknoir_prepend_path "$HOME/go/bin"
_teknoir_prepend_path "$HOME/.cargo/bin"
_teknoir_prepend_path "/home/linuxbrew/.linuxbrew/sbin"
_teknoir_prepend_path "/home/linuxbrew/.linuxbrew/bin"
_teknoir_prepend_path "$HOME/bin"
_teknoir_prepend_path "$HOME/.local/bin"
export PATH
unset -f _teknoir_prepend_path

if [ -r /etc/teknoir/kubeconfig ] && [ -z "${KUBECONFIG:-}" ]; then
  export KUBECONFIG="${HOME}/.kube/config:/etc/teknoir/kubeconfig"
fi
