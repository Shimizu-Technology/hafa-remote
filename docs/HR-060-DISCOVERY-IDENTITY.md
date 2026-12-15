# HR-060 — Bind a discovery selection to the TV the user picked

A Samsung discovery result now carries the device ID read from the TV's local device-information endpoint alongside its Bonjour alias. Before pairing, the app reads the endpoint again and checks that ID before looking up a credential, asking for approval, opening a control socket, or saving pairing data. If a different TV answers, setup explains the mismatch and offers **Find TVs Again**.

| Scenario | Expected result |
| --- | --- |
| A different TV answers at the selected address and already has a saved credential | No credential read, approval prompt, socket open, credential write, or saved alias change |
| The selected TV answers with the same device ID | Pairing proceeds and keeps its advertised name and alias |
| An older manually paired TV has no saved Bonjour alias and moves to a new address | Discovery locates it by its stable ID and pairing reuses its existing credential |
| The user enters an address for a fresh manual connection | Pairing uses the identity returned by the preflight |

## Verification

- Unit tests exercise address reuse, conflicting saved and discovered IDs, matching identity, existing manual credentials, and fresh manual pairing. All new fixtures use synthetic IDs and RFC 5737 addresses.
- The setup UI test exercises the mismatch message and verifies that searching again can connect to the selected TV at its new address. The gate also validates the brand-neutral public build.
- Physical evidence is pending on Leon's Q70AA. Verify discovery and approval, then repeat after a DHCP move. Where a second compatible TV is available, have it take the first TV's old address after discovery and verify the app offers a new search before either TV receives an approval prompt.
