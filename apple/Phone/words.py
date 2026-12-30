"""Stops the build if a text of the iPhone app or its extension is missing in Japanese, or is left over.

The texts are in the code, in English. What starts with a capital or a digit is one, and what is not for
reading does not, or is given as `verbatim:`.
"""
import pathlib
import re
import sys

here = pathlib.Path(__file__).parent
japanese = re.compile("[\u3040-\u30ff\u3400-\u9fff]")
literal = r'"((?:[^"\\\n]|\\.)*)"'
# What is put into a text is a text itself. The table has a place for it.
inserted = re.compile(r"\\\((?:[^()]|\([^()]*\))*\)")
wrong = []


def table(name):
    text = (here / name).read_text("utf-8")
    pairs = re.findall(rf"^{literal} = {literal};$", text, re.M)
    if len(pairs) != sum(line.startswith('"') for line in text.splitlines()):
        wrong.append(f"{name}: a line that cannot be read")
    if len(pairs) != len(dict(pairs)):
        wrong.append(f"{name}: a text twice")
    return dict(pairs)


def same(what, wanted, there):
    wrong.extend(f"{what}: no Japanese for “{t}”" for t in sorted(wanted - there.keys()))
    wrong.extend(f"{what}: no longer used: “{t}”" for t in sorted(there.keys() - wanted))
    wrong.extend(f"{what}: not as many places: “{t}”" for t, ja in there.items() if t.count("%@") != len(re.findall(r"%(?:\d\$)?@", ja)))
    wrong.extend(f"{what}: not Japanese: “{t}”" for t, ja in there.items() if not japanese.search(ja))


used = set()
for file in sorted(f for folder in ("Phone", "PhoneVault", "PhoneFill") for f in here.parent.glob(f"{folder}/*.swift")):
    code = file.read_text("utf-8")
    if japanese.search(code):
        wrong.append(f"{file.name}: Japanese in the code")
    used |= {inserted.sub("%@", t) for before, t in re.findall(rf"(verbatim: )?{literal}", code) if not before and re.match("[A-Z0-9]", t)}

english = table("en.lproj/Localizable.strings")
pushed = re.search(rf"^const TEXT = {literal};$", (here / "../../relay/push.mjs").read_text("utf-8"), re.M)
if not pushed or english != {pushed[1]: pushed[1]}:
    wrong.append("en.lproj: not the text that relay/push.mjs names")
same("ja.lproj/Localizable.strings", used | english.keys(), table("ja.lproj/Localizable.strings"))

project = (here / "../project.yml").read_text("utf-8")
phone = re.search(r"^  GluonPhone:\n(.*?)^  \S", project, re.M | re.S)[1]
same("ja.lproj/InfoPlist.strings", set(re.findall(r"^ +(NS\w+UsageDescription):", phone, re.M)), table("ja.lproj/InfoPlist.strings"))

for w in wrong:
    print(f"error: {w}")
sys.exit(bool(wrong))
