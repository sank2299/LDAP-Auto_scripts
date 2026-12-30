# LDAP-Auto_scripts
LDAP setup

## Generalized LDAP Setup Overview

A centralized Linux LDAP deployment uses a **hub-and-spoke** identity architecture: one central directory server stores all user accounts, groups, and sudo policies, while client nodes authenticate against it over encrypted **LDAPS (port 636)** using **SSSD**.

```text
┌───────────────────────────────────────┐        LDAPS (636)        ┌───────────────────────────────────────┐
│   Central LDAP Server (389 DS)        │ ────────────────────────▶ │   Client Nodes (SSSD: nss, pam, sudo) │
│   • Base DN : dc=example,dc=local     │                           │   • Resolves POSIX UIDs / GIDs        │
│   • OUs     : people, groups,         │                           │   • Authenticates SSH / PAM logins    │
│               sudoers, services       │                           │   • Enforces centralized LDAP sudo    │
│   • Storage : NFS Export (/home)      │ ────── NFSv4 Mount ─────▶ │   • Mounts shared /home/<user>        │
└───────────────────────────────────────┘                           └───────────────────────────────────────┘



Standard Deployment Flow
Directory Server Bootstrap

Install 389-ds-base and initialize a directory instance with a base suffix (e.g., dc=example,dc=local).

Enable LDAPS (port 636) with TLS certificates for network clients and LDAPI (local Unix socket with EXTERNAL SASL) for passwordless local root administration.

Directory Structure & Schema

Organize entries under standard Organizational Units (OUs):

ou=people — POSIX user accounts (posixAccount)

ou=groups — POSIX groups (posixGroup + groupOfNames for dual rfc2307 memberUid and rfc2307bis member DN compatibility)

ou=sudoers — Centralized sudoRole rules for cluster-wide privilege management

ou=services — Dedicated low-privilege service bind accounts (e.g., sssd-bind)

TLS Trust & Service Bind Account

Distribute the LDAP server's CA certificate to all client nodes (e.g., /etc/openldap/certs/ca.crt).

Create a read-only bind account under ou=services so client SSSD daemons can query the directory without using the Directory Manager root credentials.

Client Node Integration (SSSD & NSS)

Install sssd and sssd-ldap on every client node (or bake them into a stateless/PXE node image).

Configure /etc/sssd/sssd.conf with services = nss, pam, sudo, id_provider = ldap, auth_provider = ldap, sudo_provider = ldap, and the TLS CA certificate path.

Update /etc/nsswitch.conf (via authselect) so passwd, group, and sudoers resolve against files sss.
