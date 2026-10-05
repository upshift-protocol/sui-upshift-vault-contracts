#!/usr/bin/env python3
"""Check authorization visibility and abilities using external Move packages."""

import re
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
IMPORTS = """module auth_type_checks::checks;
use upshift_vault::{auth::{Self, Auth}, roles::{Roles, OwnerRole, OperatorRole}};
public struct ScopeA has drop {}
public struct ScopeB has drop {}
"""
CASES = {
    "valid": (
        """public fun read(proof: &Auth<ScopeA, OperatorRole>): address {
    auth::addr(proof)
}
""",
        None,
    ),
    "package_only_constructor": (
        """public fun issue(roles: &Roles, sender: address): Auth<ScopeA, OperatorRole> {
    auth::new(roles, sender)
}
""",
        "EC04001",
    ),
    "private_fields": (
        """public fun forge(sender: address): Auth<ScopeA, OperatorRole> {
    Auth(sender)
}
""",
        "EC04001",
    ),
    "different_scope": (
        """fun use_b(_proof: &Auth<ScopeB, OperatorRole>) {}
public fun use_a(proof: &Auth<ScopeA, OperatorRole>) { use_b(proof) }
""",
        "EC04007",
    ),
    "different_role": (
        """fun use_operator(_proof: &Auth<ScopeA, OperatorRole>) {}
public fun use_owner(proof: &Auth<ScopeA, OwnerRole>) { use_operator(proof) }
""",
        "EC04007",
    ),
    "cannot_copy": (
        """public fun duplicate(proof: &Auth<ScopeA, OperatorRole>): Auth<ScopeA, OperatorRole> {
    *proof
}
""",
        "EC05001",
    ),
    "cannot_store": (
        """public struct StoredAuth has store { proof: Auth<ScopeA, OperatorRole> }
""",
        "EC05001",
    ),
}


def main():
    with tempfile.TemporaryDirectory(prefix="upshift-auth-types-") as temporary:
        for name, (body, expected_error) in CASES.items():
            package = Path(temporary) / name
            (package / "sources").mkdir(parents=True)
            (package / "Move.toml").write_text(
                '[package]\nname = "auth_type_checks"\nedition = "2024"\n'
                '[dependencies]\nupshift_vault = { local = "'
                + (ROOT / "packages/upshift_vault").as_posix()
                + '" }\n'
            )
            (package / "sources/checks.move").write_text(
                "#[allow(unused_use)]\n" + IMPORTS + body
            )
            result = subprocess.run(
                ["sui", "move", "--warnings-are-errors", "build", "--path", str(package),
                 "--build-env", "testnet"],
                capture_output=True,
                text=True,
                timeout=120,
            )
            output = re.sub(r"\x1b\[[0-9;]*m", "", result.stdout + result.stderr)
            if expected_error is None:
                assert result.returncode == 0, output
            else:
                assert result.returncode != 0 and f"error[{expected_error}]" in output, output
            print(f"PASS {name}", flush=True)


if __name__ == "__main__":
    main()
