#!/usr/bin/env bash
# Move an installed GitHub Actions runner to a dedicated user with its own rootless Docker daemon.
#
# The system Docker daemon and its containers are left untouched: the rootless daemon has its own socket,
# images, containers and network, and the runner user is not in the docker group, so jobs cannot reach
# the system daemon or gain root on the host.
#
# Usage (as root):  setup-rootless-runner.sh [FILE_THAT_SHOULD_STAY_PRIVATE...]
#   RUNNER_DIR   runner installation directory   (default: /opt/actions-runner-npmplus)
#   RUNNER_USER  dedicated user to create or use (default: gh-npmplus)
# Each FILE argument is checked: a warning is printed when the runner user can read it.
set -euo pipefail

RUNNER_DIR=${RUNNER_DIR:-/opt/actions-runner-npmplus}
RUNNER_USER=${RUNNER_USER:-gh-npmplus}

step() { printf '\n==> %s\n' "$*"; }
fail() { printf 'ERREUR : %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || fail "lancer ce script en root."
[ -x "${RUNNER_DIR}/svc.sh" ] || fail "aucun runner installé dans ${RUNNER_DIR}."
command -v systemctl > /dev/null || fail "systemd est nécessaire."

step "Paquets du mode rootless (le Docker système n'est pas modifié)"
docker_version="$(dpkg-query -W -f='${Version}' docker-ce 2> /dev/null)" \
    || fail "Docker n'est pas installé depuis le dépôt officiel (paquet docker-ce absent)."
packages=(uidmap dbus-user-session slirp4netns "docker-ce-rootless-extras=${docker_version}")
apt-get update -qq
plan="$(apt-get install --simulate --no-install-recommends "${packages[@]}")"
# Only add new packages: an upgrade shows the installed version in brackets ("Inst name [old] (new ...)").
if grep -E '^Remv |^Inst [^ ]+ \[' <<< "${plan}"; then
    fail "apt voudrait mettre à jour ou supprimer les paquets ci-dessus : arrêt, rien n'a été changé."
fi
new_packages="$(awk '/^Inst / { print "  " $2 }' <<< "${plan}")"
if [ -n "${new_packages}" ]; then
    printf "Paquets qui vont être ajoutés (aucun paquet existant n'est modifié) :\n%s\n" "${new_packages}"
    read -r -p "Continuer ? [o/N] " answer
    [[ "${answer}" =~ ^[oOyY]$ ]] || fail "annulé, rien n'a été changé."
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${packages[@]}"
fi

if [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2> /dev/null || echo 0)" = 1 ]; then
    step "Profil AppArmor pour rootlesskit (Ubuntu 24.04 et plus)"
    cat > /etc/apparmor.d/usr.bin.rootlesskit << 'PROFILE'
abi <abi/4.0>,
include <tunables/global>

profile rootlesskit /usr/bin/rootlesskit flags=(unconfined) {
  userns,

  include if exists <local/rootlesskit>
}
PROFILE
    # Load only this profile: profiles of running containers are not reloaded.
    apparmor_parser -r /etc/apparmor.d/usr.bin.rootlesskit
fi

step "Utilisateur dédié ${RUNNER_USER} (sans le groupe docker)"
if ! id "${RUNNER_USER}" > /dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "${RUNNER_USER}"
fi
if id -nG "${RUNNER_USER}" | tr ' ' '\n' | grep -qx docker; then
    gpasswd -d "${RUNNER_USER}" docker
fi
# Subordinate IDs for the containers, after every range already assigned on this host.
for map in subuid subgid; do
    if ! grep -q "^${RUNNER_USER}:" "/etc/${map}"; then
        start="$(awk -F: '{ end = $2 + $3; if (end > max) max = end } END { print (max > 100000 ? max : 100000) }' \
            "/etc/${map}" 2> /dev/null || echo 100000)"
        usermod "--add-${map}s" "${start}-$((start + 65535))" "${RUNNER_USER}"
    fi
done
uid="$(id -u "${RUNNER_USER}")"
home="$(getent passwd "${RUNNER_USER}" | cut -d: -f6)"
loginctl enable-linger "${RUNNER_USER}"
for _ in $(seq 1 30); do
    [ -S "/run/user/${uid}/bus" ] && break
    sleep 1
done
[ -S "/run/user/${uid}/bus" ] || fail "la session systemd de ${RUNNER_USER} n'a pas démarré."
user_env=(XDG_RUNTIME_DIR="/run/user/${uid}" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus")

step "Docker rootless de ${RUNNER_USER}"
(cd "${home}" && sudo -u "${RUNNER_USER}" env "${user_env[@]}" dockerd-rootless-setuptool.sh install)
socket="/run/user/${uid}/docker.sock"
for _ in $(seq 1 30); do
    [ -S "${socket}" ] && break
    sleep 1
done
[ -S "${socket}" ] || fail "le Docker rootless n'a pas démarré (journalctl --user -u docker en tant que ${RUNNER_USER})."

step "Bascule du runner sur ${RUNNER_USER}"
cd "${RUNNER_DIR}"
./svc.sh stop || true
./svc.sh uninstall || true
chown -R "${RUNNER_USER}:" "${RUNNER_DIR}"
touch .env
grep -v '^DOCKER_HOST=' .env > .env.new || true
echo "DOCKER_HOST=unix://${socket}" >> .env.new
mv .env.new .env
chown "${RUNNER_USER}:" .env
./svc.sh install "${RUNNER_USER}"
./svc.sh start

step "Vérifications"
info="$(sudo -u "${RUNNER_USER}" env DOCKER_HOST="unix://${socket}" docker info \
    --format 'rootless={{json .SecurityOptions}} stockage={{.Driver}} version={{.ServerVersion}}')"
echo "${info}"
grep -q rootless <<< "${info}" || fail "le Docker de ${RUNNER_USER} n'est pas en mode rootless."
if grep -q 'stockage=vfs' <<< "${info}"; then
    echo "ATTENTION : stockage vfs (lent et gourmand en disque) ; le noyau ne permet pas overlay en rootless."
fi
sudo -u "${RUNNER_USER}" env DOCKER_HOST="unix://${socket}" docker run --rm alpine:3.22 echo "conteneur rootless : OK"
if sudo -u "${RUNNER_USER}" test -r /var/run/docker.sock -a -w /var/run/docker.sock; then
    echo "ATTENTION : ${RUNNER_USER} a accès au Docker système."
else
    echo "Docker système inaccessible pour ${RUNNER_USER} : OK"
fi
for file in "$@"; do
    if sudo -u "${RUNNER_USER}" test -r "${file}"; then
        echo "ATTENTION : ${RUNNER_USER} peut lire ${file} (chmod o-r conseillé)."
    else
        echo "Illisible pour ${RUNNER_USER} : ${file}"
    fi
done
systemctl --no-pager --lines=0 status "actions.runner.*" | grep -E '●|Active:|User' || true
echo
echo "Terminé. Le runner tourne sous ${RUNNER_USER} avec son propre Docker rootless."
