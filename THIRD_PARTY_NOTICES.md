# Third-party notices

The repository redistributes one third-party file. Everything else listed here is a dependency that is
**downloaded at install time** from its official source and is not redistributed in this repository.

## Redistributed

| Component | Version | License | Location |
|---|---|---|---|
| QR Code Generator for JavaScript (Kazuhiko Arase) | 2.0.4 | MIT | `web/assets/vendor/qrcode.js` |

```
Copyright (c) 2009 Kazuhiko Arase
URL: http://www.d-project.com/
Licensed under the MIT license: http://www.opensource.org/licenses/mit-license.php
The word 'QR Code' is registered trademark of DENSO WAVE INCORPORATED
```

The interface 3.0 (`web/next/app`) is compiled from `frontend/` and includes the components below. Their license texts are in `web/next/LICENSES.txt`.

| Component | License |
|---|---|
| React, React DOM, scheduler | MIT |
| TanStack Query | MIT |
| Lucide | ISC |
| Inter | SIL Open Font License 1.1 |
| JetBrains Mono | SIL Open Font License 1.1 |

## Installed by the setup scripts (not redistributed)

| Component | License | Notes |
|---|---|---|
| PowerShell 7 | MIT | Microsoft |
| Pode | MIT | Web server framework (PowerShell Gallery) |
| VMware PowerCLI / VCF.PowerCLI | Broadcom/VMware license | Required for vSphere items; subject to its own license terms |
| AWS Tools for PowerShell | Apache-2.0 | Optional, Cloud Ops (AWS) |
| Az PowerShell modules | MIT | Optional, Cloud Ops (Azure) |
| OpenLDAP client library (libldap) | OpenLDAP Public License | Linux, LDAP sign-in |
| AlmaLinux OS | Various (mostly GPL) | OVA appliance base image, built by the user with Packer |

Product names and trademarks (VMware, vSphere, Microsoft, Active Directory, Azure, AWS, AlmaLinux and others)
belong to their respective owners. This project is not affiliated with or endorsed by any of them.
