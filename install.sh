#!/usr/bin/env bash
# Links lwe, its units and the Noctalia plugin to this folder. Run it again after moving the folder.
# install.sh --uninstall takes the links away; your config, picks and cache stay.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
bin=$HOME/.local/bin/lwe
units=$HOME/.config/systemd/user
plugin=$HOME/.local/share/noctalia/plugins/lwe
config=$HOME/.config/lwe/config.toml

if [[ ${1:-} == --uninstall ]]; then
	if [[ -x $bin ]]; then "$bin" stop || true; fi
	for l in "$bin" "$units/lwe@.service" "$units/lwe-restore.service" "$units/graphical-session.target.wants/lwe-restore.service" "$plugin"; do
		if [[ -L $l ]]; then unlink "$l"; echo "removed $l"; fi
	done
	systemctl --user daemon-reload
	exit 0
fi

link() { # link SOURCE PLACE
	if [[ -e $2 && ! -L $2 ]]; then echo "$2 is a real file, not a link: move it away first" >&2; exit 1; fi
	mkdir -p "$(dirname "$2")"
	ln -sfn "$1" "$2"
	echo "linked $2"
}
link "$here/lwe" "$bin"
link "$here/systemd/lwe@.service" "$units/lwe@.service"
link "$here/systemd/lwe-restore.service" "$units/lwe-restore.service"
if command -v noctalia >/dev/null; then link "$here/noctalia" "$plugin"; fi
if [[ ! -e $config ]]; then
	mkdir -p "$(dirname "$config")"
	cp "$here/config.example.toml" "$config"
	echo "wrote $config"
fi
systemctl --user daemon-reload
systemctl --user enable --force lwe-restore.service
echo "Next: lwe doctor. For the picker: noctalia msg plugins enable suz/lwe"
