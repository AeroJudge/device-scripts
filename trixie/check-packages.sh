#!/bin/bash
#
# APT pre-install hook used by trixie/judge_setup.sh for its one package
# installation. APT runs it after deciding every action and before dpkg changes
# anything. A nonzero exit stops the installation.
#
# Setup may add packages. It must never upgrade, downgrade or remove one,
# because the base image locks its versions.
#
# Input is APT hook protocol 2 on standard input: "VERSION 2", APT's settings, a
# blank line, then one line for each action:
#   package  installed-version  comparison  proposed-version  file-or-action
# A package that is not installed has "-" as its installed version. The
# comparison sign is "<" for both a new package and an upgrade, so it is not used.

set -u

reject() {
    echo "Package check: $*. No package was changed." >&2
    exit 1
}

IFS= read -r line || reject "no action list was received"
[ "$line" = "VERSION 2" ] || reject "expected APT hook protocol 2, received '$line'"

while true; do
    IFS= read -r line || reject "the action list ended early"
    [ -n "$line" ] || break
done

actions=0
rejected=0
while IFS= read -r line || [ -n "$line" ]; do
    read -r -a field <<< "$line"
    [ "${#field[@]}" -eq 5 ] || reject "unreadable action '$line'"
    package=${field[0]} installed=${field[1]} proposed=${field[3]} action=${field[4]}
    case "${field[2]}" in '<'|'='|'>') ;; *) reject "unreadable action '$line'" ;; esac

    if [ "$proposed" = - ] || [ "$action" = '**REMOVE**' ]; then
        echo "Package check: $package $installed would be removed." >&2
        rejected=1
    elif [ "$installed" != - ]; then
        echo "Package check: $package $installed would be replaced by $proposed." >&2
        rejected=1
    elif [[ $action != /*.deb && $action != '**CONFIGURE**' ]]; then
        reject "unreadable action '$line'"
    fi
    actions=$((actions + 1))
done

[ "$actions" -gt 0 ] || reject "the action list was empty"
[ "$rejected" -eq 0 ] || reject "only additions are allowed"
echo "Package check: $actions actions, additions only."
