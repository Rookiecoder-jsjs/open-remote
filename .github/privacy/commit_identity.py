# SPDX-License-Identifier: GPL-3.0-only
"""Validate original Git identities without logging names, emails or messages."""
import re

OWNER = b"pepedd864"
ADDRESS = b"63275695+pepedd864@users.noreply.github.com"
IDENT = re.compile(rb"([^<>\x00-\x1f]+) <([^<>@\s]+)@([^<>@\s]+)>(?: -?\d+ [+-]\d{4})?")
LOCAL = re.compile(rb"(?:^|\.)(?:local|lan|localhost|localdomain|home|internal|home\.arpa)$", re.I)
PRIVATE = re.compile(
    rb"@(?:[\w-]+\.)*(?:local|lan|localhost|localdomain|home|internal|home\.arpa)\b(?!\.[\w-])"
    rb"|/(?:Users|home)/[^/\s]+/|[a-z]:[\\/]Users[\\/][^\\/\s]+[\\/]", re.I)
TRAILER = re.compile(rb"^(?:co-authored-by|signed-off-by|reviewed-by|acked-by|tested-by):[ \t]*(.*)$", re.I | re.M)


def check_identity(raw, *, publisher=False, account=b""):
    match = IDENT.fullmatch(raw.strip())
    if not match or not match[1].strip():
        raise ValueError("missing or invalid Git identity")
    name, mailbox, domain = match.groups()
    name = name.strip()
    domain = domain.lower().rstrip(b".")
    if b"." not in domain or LOCAL.search(domain) or domain.startswith(b"["):
        raise ValueError("local Git identity")
    if account and account.lower() in (name.lower(), mailbox.lower().split(b"+", 1)[0]):
        raise ValueError("local account name used as Git identity")
    email = mailbox + b"@" + domain
    maintainer = (name.lower() == OWNER or email.lower() in (ADDRESS, OWNER + b"@users.noreply.github.com")
                  or email.lower().startswith(b"63275695+") and domain == b"users.noreply.github.com")
    if (publisher or maintainer) and (name != OWNER or email != ADDRESS):
        raise ValueError("expected the project maintainer's GitHub noreply identity")


def check_message(body, *, account=b""):
    if PRIVATE.search(body):
        raise ValueError("private path or local email in message")
    if account and re.search(rb"(?<![\w-])" + re.escape(account) + rb"(?![\w-])", body, re.I):
        raise ValueError("local account in message")
    for match in TRAILER.finditer(body):
        value = match[1].strip()
        if b"@" in value or b"<" in value:
            check_identity(value, account=account)


def check_object(kind, data, *, account=b""):
    header, _, body = data.partition(b"\n\n")
    if kind == b"tag":
        if b"type commit" not in header.splitlines():
            raise ValueError("only direct commit tags are supported")
        roles = (b"tagger",)
    elif kind == b"commit":
        roles = (b"author", b"committer")
    else:
        raise ValueError("expected a commit or annotated tag")
    for role in roles:
        matches = [line[len(role) + 1:] for line in header.split(b"\n") if line.startswith(role + b" ")]
        if len(matches) != 1:
            raise ValueError(f"invalid {role.decode()}")
        try:
            check_identity(matches[0], account=account)
        except ValueError as error:
            raise ValueError(f"{role.decode()} — {error}") from None
    check_message(body, account=account)
    return body
