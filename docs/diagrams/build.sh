#!/bin/bash
# Rebuilds the README diagrams: TikZ -> PDF (lualatex) -> transparent PNG at 3x.
# One image per colour scheme; the README picks with <picture>.
set -euo pipefail
cd "$(dirname "$0")"
out=../img
for src in *.tex; do
    name=${src%.tex}
    for theme in light dark; do
        lualatex -interaction=nonstopmode -halt-on-error -jobname="$name-$theme" \
            "\def\theme{$theme}\input{$name}" >/dev/null
        swift render.swift "$name-$theme.pdf" "$out/$name-$theme.png" 3
    done
done
rm -f ./*.aux ./*.log ./*.pdf
