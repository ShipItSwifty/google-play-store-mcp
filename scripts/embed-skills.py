"""Embed the plugin workflows in the standalone executable."""
import textwrap
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
output = root / "Sources/GooglePlayMCPServer/EmbeddedSkills.swift"
skills = sorted((root / "plugins/google-play-store/skills").glob("*/SKILL.md"))
entries = []
for path in skills:
    markdown = textwrap.indent(path.read_text(), "    ")
    entries.append(f'    "{path.parent.name}": #"""\n{markdown}\n    """#,')
source = "let embeddedSkills = [\n" + "\n".join(entries) + "\n]\n"
if "--check" in sys.argv:
    if output.read_text() != source:
        sys.exit("Run python3 scripts/embed-skills.py to refresh the embedded skills.")
else:
    output.write_text(source)
