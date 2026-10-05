#!/usr/bin/env python3
"""Publish two share templates on an isolated local Sui network and verify them.

Requires the Sui CLI. Uses temporary genesis accounts and an explicit local client
config; never reads the user's wallet or connects to a public network.
"""

import json
import os
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
GAS_BUDGET = "100000000"


def command(args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=180)
    if result.returncode != 0:
        raise RuntimeError(f"Command failed: {' '.join(args)}\n{result.stdout}{result.stderr}")
    return result.stdout


def created(transaction, object_type):
    matches = [change for change in transaction["objectChanges"]
               if change["type"] == "created" and change.get("objectType") == object_type]
    assert len(matches) == 1, matches
    return matches[0]


def wait_for_node(url, node, client_command):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if node.poll() is not None:
            raise RuntimeError("Local Sui node exited before becoming ready")
        request = urllib.request.Request(
            url,
            data=json.dumps({"jsonrpc": "2.0", "id": 1,
                             "method": "sui_getLatestCheckpointSequenceNumber",
                             "params": []}).encode(),
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=2) as response:
                if "result" in json.load(response):
                    # The CLI's gRPC index can lag JSON-RPC during startup.
                    ready = subprocess.run(client_command + ["gas"], capture_output=True, timeout=2)
                    if ready.returncode == 0:
                        return
        except (urllib.error.URLError, TimeoutError, subprocess.TimeoutExpired):
            pass
        time.sleep(0.5)
    raise RuntimeError("Local Sui node did not become ready within 60 seconds")


def verify_share(client, temporary, label):
    package = temporary / f"share_{label}"
    shutil.copytree(ROOT / "packages/upshift_share_template", package,
                    ignore=shutil.ignore_patterns("build", "Published.toml"))
    # Genesis uses this CLI's framework, while Move.lock pins a different revision.
    # This skip applies only to the disposable local integration test.
    published = client("test-publish", str(package), "--build-env", "testnet",
                       "--pubfile-path", str(temporary / f"published_{label}.toml"),
                       "--gas-budget", GAS_BUDGET, "--skip-dependency-verification")
    package_id = next(change["packageId"] for change in published["objectChanges"]
                      if change["type"] == "published")
    share_type = f"{package_id}::share::SHARE"
    sender = published["transaction"]["data"]["sender"]
    creator = created(published, f"{package_id}::share::ShareCreatorCap")
    assert creator["owner"] == {"AddressOwner": sender}
    assert not any(change.get("objectType") in {
        f"0x2::coin::TreasuryCap<{share_type}>",
        f"0x2::coin_registry::MetadataCap<{share_type}>",
        f"0x2::coin_registry::Currency<{share_type}>",
    } for change in published["objectChanges"])
    registered = client("ptb", "--move-call", f"{package_id}::share::create_share",
                        f"@{creator['objectId']}", "@0xC", "--assign", "caps",
                        "--transfer-objects", "[caps.0, caps.1]", f"@{sender}",
                        "--gas-budget", GAS_BUDGET, "--json")
    treasury = created(registered, f"0x2::coin::TreasuryCap<{share_type}>")
    metadata = created(registered, f"0x2::coin_registry::MetadataCap<{share_type}>")
    currency = created(registered, f"0x2::coin_registry::Currency<{share_type}>")
    assert treasury["owner"] == {"AddressOwner": sender}
    assert metadata["owner"] == {"AddressOwner": sender}
    assert "Shared" in currency["owner"]
    assert any(change["type"] == "deleted" and change["objectId"] == creator["objectId"]
               for change in registered["objectChanges"])

    def supply():
        return int(client("object", treasury["objectId"])["content"]["total_supply"]["value"])

    assert supply() == 0
    fields = client("object", currency["objectId"])["content"]
    assert fields["decimals"] == 9
    assert fields["symbol"] == "UPSHARE"
    assert fields["name"] == "Upshift Share"
    assert fields["description"] == "Upshift vault share currency"
    assert fields["icon_url"] == "https://example.com/icon.png"
    assert fields["regulated"] == {"@variant": "Unregulated"}
    assert fields["supply"] == {"@variant": "Unknown"}
    assert fields["treasury_cap_id"] == treasury["objectId"]
    assert fields["metadata_cap_id"] == {"@variant": "Claimed", "pos0": metadata["objectId"]}

    minted = client("call", "--package", "0x2", "--module", "coin",
                    "--function", "mint_and_transfer", "--type-args", share_type,
                    "--args", treasury["objectId"], "123", sender, "--gas-budget", GAS_BUDGET)
    coin = created(minted, f"0x2::coin::Coin<{share_type}>")
    assert coin["owner"] == {"AddressOwner": sender}
    assert int(client("object", coin["objectId"])["content"]["balance"]) == 123
    assert supply() == 123
    burned = client("call", "--package", "0x2", "--module", "coin", "--function", "burn",
                    "--type-args", share_type, "--args", treasury["objectId"], coin["objectId"],
                    "--gas-budget", GAS_BUDGET)
    assert any(change["type"] == "deleted" and change["objectId"] == coin["objectId"]
               for change in burned["objectChanges"])
    assert supply() == 0
    print(f"PASS share_{label}: publish, registration, metadata, capabilities, mint/burn", flush=True)
    return share_type, treasury["objectId"], metadata["objectId"], currency["objectId"]


def main():
    with tempfile.TemporaryDirectory(prefix="upshift-share-publish-") as directory:
        temporary = Path(directory)
        network = temporary / "network"
        network.mkdir()
        command(["sui", "genesis", "--working-dir", str(network), "--committee-size", "1"])
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
        url = f"http://127.0.0.1:{port}"
        config = network / "client.yaml"
        generated = config.read_text()
        # Keep only the generated wallet's local environment.
        address = re.search(r'^active_address: "?(0x[0-9a-f]+)"?$', generated, re.MULTILINE)
        assert address, "Generated client config has no active address"
        config.write_text(
            f"keystore:\n  File: {json.dumps(str(network / 'sui.keystore'))}\n"
            f"envs:\n  - alias: localnet\n    rpc: {json.dumps(url)}\n"
            f"active_env: localnet\nactive_address: {json.dumps(address.group(1))}\n"
        )
        base = ["sui", "client", "--client.config", str(config), "--client.env", "localnet", "--json"]

        def client(*args):
            # PTB has its own --json flag; using the client flag as well emits two values.
            client_base = base[:-1] if args[0] == "ptb" else base
            value = json.loads(command(client_base + list(args)))
            if "effects" in value:
                assert value["effects"]["status"]["status"] == "success", value["effects"]["status"]
            return value

        with (temporary / "node.log").open("w") as log:
            node = subprocess.Popen(
                ["sui", "start", "--network.config", str(network), "--fullnode-rpc-port", str(port)],
                stdout=log, stderr=subprocess.STDOUT, start_new_session=True,
            )
            try:
                wait_for_node(url, node, base)
                first = verify_share(client, temporary, "a")
                second = verify_share(client, temporary, "b")
                assert all(a != b for a, b in zip(first, second))
                print("PASS independent Share types and capabilities across publishes", flush=True)
            finally:
                if node.poll() is None:
                    os.killpg(node.pid, signal.SIGTERM)
                    try:
                        node.wait(timeout=15)
                    except subprocess.TimeoutExpired:
                        os.killpg(node.pid, signal.SIGKILL)
                        node.wait(timeout=5)


if __name__ == "__main__":
    main()
