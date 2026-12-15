# HR-060 — Bind a discovery selection to the TV the user picked

A Samsung discovery result uses the device ID read from the TV's local device-information endpoint. The app uses the name returned by that endpoint when available and keeps a Bonjour alias only when the endpoint reports a matching ID or DUID. Before pairing, the app bypasses the local HTTP cache and checks the endpoint again, before any credential lookup, approval prompt, control socket, or pairing save. If a different TV answers, setup explains the mismatch and offers **Find TVs Again**.

| Scenario | Expected result |
| --- | --- |
| A different TV answers at the selected address and already has a saved credential | No credential read, approval prompt, socket open, credential write, or saved alias change |
| The selected TV answers with the same device ID | Pairing proceeds and keeps the verified discovery metadata |
| An older manually paired TV has no saved Bonjour alias and moves to a new address | Discovery locates it by its stable ID and pairing reuses its existing credential |
| A saved TV's Bonjour alias changes | An identity lookup still finds the saved ID at the new endpoint, even if a different TV advertises the old alias |
| A cached advertisement for TV A resolves to TV B, and A advertises at its new address | Either arrival order lists A and B under their verified IDs. Only A retains A's alias, and A's lookup completes at its new address |
| TV B moves to an endpoint previously verified for TV A | The latest REST response gives B that endpoint. A returns to the list when a new response verifies A's location |
| The user enters an address for a fresh manual connection | Pairing uses the identity returned by the preflight |
| After a discovery mismatch, the user retries that address manually and the replacement TV rejects its credential or presents a changed certificate | **Forget Saved Pairing and Retry** removes the credential selected by the failed manual attempt. The originally selected TV's credential stays intact |

## Verification

- Unit tests exercise both discovery event orders, occupied endpoint moves, saved identity lookups, cache bypass, and repair after a reused address rejects a credential. All new fixtures use synthetic IDs and RFC 5737 addresses.
- The setup UI test exercises the mismatch message and verifies that searching again can connect to the selected TV at its new address. The gate also validates the brand-neutral public build.
- Physical evidence is pending on Leon's Q70AA. Verify discovery and approval, then repeat after a DHCP move. Where a second compatible TV is available, have it take the first TV's old address after discovery and verify the app offers a new search before either TV receives an approval prompt.
