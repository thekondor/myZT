# myZT

A Spotlight-style macOS launcher for the local [ZeroTier](https://www.zerotier.com) service.
Independent client, **not an official ZeroTier product**.

<table>
  <tr>
    <td><img src="docs/screenshots/01-root.png" alt="Root" width="400"></td>
    <td><img src="docs/screenshots/02-network.png" alt="Network" width="400"></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/03-confirm-disconnect.png" alt="Disconnect confirmation" width="400"></td>
    <td><img src="docs/screenshots/04-join.png" alt="Join dialog" width="400"></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/05-settings.png" alt="Settings" width="400"></td>
    <td></td>
  </tr>
</table>

## Features

- List joined networks with live status (OK, connecting, SSO required)
- Join a network by typing its 16-digit ID
- Drill into a network and toggle **Managed Addresses**, **Global IPs**, **Default Route**, **DNS**
- Copy network ID, node address, Ethernet address, device name, assigned addresses and routes
- Disconnect with settings remembered, then reconnect or forget later
- Disconnected networks stay listed with a Connect label
- Open SSO login links, see node and service status
- Fuzzy search over networks and actions, fully keyboard driven
- Lives in the menu bar; the panel hides on focus loss
- Optional system notifications for connected, disconnected and SSO-required (off by default)
- Optional Start at Login, menu bar only (off by default)
- Shortcuts actions **Connect to Network** and **Disconnect Network**: pick a network inline, saved networks reconnect with their remembered settings; the panel stays closed unless you turn on Show Panel in Settings

Requires macOS 26 or newer and [ZeroTier One](https://www.zerotier.com/download/) running.

## License

Copyright © 2026 Andrey Sichevoy (aka Andrew Sichevoi).

Project: <https://github.com/thekondor/myzt>

myZT is free software: you can redistribute it and/or modify it under the terms of the
GNU General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY
WARRANTY. See [LICENSE](LICENSE).
