"""Throwaway certificates, made with the openssl that macOS ships.

root -> link -> issuer -> leaf. A real server with the fault of September 2026 sends leaf and issuer but not the link that
ties the issuer's signer to an old root; "missing-link" does the same. "full" sends all three.
"""
import os
import subprocess

OPENSSL = "/usr/bin/openssl"
CA = "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n"
LEAF = "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n"


def make_certificates(folder, mode):
    def openssl(*arguments):
        subprocess.run([OPENSSL, *arguments], cwd=folder, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60)

    def key_and_request(name, subject):
        openssl("req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", name + ".key", "-out", name + ".csr", "-subj", "/CN=" + subject)

    def sign(name, signer, extensions):
        with open(os.path.join(folder, name + ".ext"), "w") as f:
            f.write(extensions)
        openssl("x509", "-req", "-sha256", "-in", name + ".csr", "-CA", signer + ".pem", "-CAkey", signer + ".key",
                "-CAcreateserial", "-days", "2", "-extfile", name + ".ext", "-out", name + ".pem")

    openssl("req", "-x509", "-sha256", "-newkey", "rsa:2048", "-nodes", "-keyout", "root.key", "-out", "root.pem",
            "-days", "3", "-subj", "/CN=Stand-in Test Root")
    for name, signer, subject, extensions in (("link", "root", "Stand-in Test Link", CA),
                                              ("issuer", "link", "Stand-in Test Issuer", CA),
                                              ("leaf", "issuer", "Stand-in Test Server", LEAF)):
        key_and_request(name, subject)
        sign(name, signer, extensions)

    sent = ["leaf", "issuer"] + (["link"] if mode == "full" else [])
    chain = os.path.join(folder, "sent.pem")
    with open(chain, "w") as out:
        for name in sent:
            with open(os.path.join(folder, name + ".pem")) as f:
                out.write(f.read())
    path = lambda n: os.path.join(folder, n)
    return {"chain": chain, "key": path("leaf.key"), "root": path("root.pem"), "link": path("link.pem"), "issuer": path("issuer.pem")}
