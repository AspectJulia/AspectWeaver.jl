"""Run the public-root audit against mutations in an isolated Lake project."""

from pathlib import Path
import os
import shutil
import subprocess
from tempfile import TemporaryDirectory


def check(cwd, label, expected_exit, diagnostic, command=("lake", "build")):
    result = subprocess.run(
        command, cwd=cwd, stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT, encoding="utf-8",
    )
    if result.returncode != expected_exit or diagnostic not in result.stdout:
        raise RuntimeError(f"{label}: exit {result.returncode}\n{result.stdout}")
    print(f"{label}: exit {result.returncode}, {diagnostic}", flush=True)


def run(project):
    source = Path(__file__).resolve().parent
    shutil.copytree(source, project, ignore=shutil.ignore_patterns(".lake", "__pycache__"))
    root = project / "AspectWeaver.lean"
    with root.open("a", encoding="utf-8", newline="\n") as stream:
        stream.write("\nimport AspectWeaver.Statements.New\n")

    new = project / "AspectWeaver/Statements/New.lean"
    audit = project / "AspectWeaver/Audit.lean"
    original = audit.read_text(encoding="utf-8")
    missing = "missing audit target for statement 'AspectWeaver.Statements.newClaim'"
    statement = "def AspectWeaver.Statements.newClaim : Prop := True\n"
    family = ("abbrev NewIndices := Nat → Nat → Prop\n"
              "def AspectWeaver.Statements.newClaim : NewIndices := fun n m => n + m = n + m\n")
    proof = "theorem newProof : AspectWeaver.Statements.newClaim := True.intro\n"
    check_new = "'newProof' depends on axioms: []"

    new.write_text(statement, encoding="utf-8", newline="\n")
    check(project, "unlisted proposition", 1, missing)
    audit.write_text(original.replace("\nend AspectWeaver.Proofs", "\n  newProof\n\nend AspectWeaver.Proofs"),
                     encoding="utf-8", newline="\n")
    new.write_text(statement + proof, encoding="utf-8", newline="\n")
    check(project, "proved proposition", 0, check_new)

    new.write_text(family + "theorem newProof : AspectWeaver.Statements.newClaim 0 0 := rfl\n",
                   encoding="utf-8", newline="\n")
    check(project, "specialized family proof", 1, missing)
    new.write_text(family + "theorem newProof (n : Nat) : AspectWeaver.Statements.newClaim n n := rfl\n",
                   encoding="utf-8", newline="\n")
    check(project, "diagonal family proof", 1, missing)
    new.write_text(family + "theorem newProof (n m : Nat) : AspectWeaver.Statements.newClaim m n := rfl\n",
                   encoding="utf-8", newline="\n")
    check(project, "general family proof", 0, check_new)

    indirect = ("theorem intermediate : True := witness\n"
                "theorem newProof : AspectWeaver.Statements.newClaim := intermediate\n")
    new.write_text(statement + "axiom witness : True\n" + indirect, encoding="utf-8", newline="\n")
    check(project, "indirect forbidden axiom", 1, "'newProof' depends on forbidden axioms: [witness]")
    new.write_text(statement + "theorem witness : True := True.intro\n" + indirect,
                   encoding="utf-8", newline="\n")
    check(project, "proved intermediate", 0, check_new)

    check(project, "model source scan", 0, "trustcheck: ok (", ["lake", "exe", "trustcheck"])
    exe = project / ".lake/build/bin" / ("trustcheck.exe" if os.name == "nt" else "trustcheck")
    scanner_cwd = project.parent / "scanner"
    model_dir = scanner_cwd / "AspectWeaver"
    model_dir.mkdir(parents=True)
    check(scanner_cwd, "missing root", 1, "missing model root AspectWeaver.lean", [exe])
    model_dir.rmdir()
    (scanner_cwd / "AspectWeaver.lean").touch()
    check(scanner_cwd, "missing directory", 1, "missing model directory AspectWeaver", [exe])
    model_dir.mkdir()
    check(scanner_cwd, "empty directory", 1, "no Lean sources under AspectWeaver", [exe])


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        run(Path(directory) / "model")
