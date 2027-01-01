# Router toolkit checks

Run `python3 -m unittest discover -s tests` after changing the CLIs. The tests use a loopback server. Keep live checks read-only during an audit.

| Rule | Enforcement |
| --- | --- |
| Keep login passwords and bearer tokens out of process arguments, diagnostics, and saved login files. | The clients send curl input through stdin. `test_centrum_password`, `test_ap_session`, and `test_ap_rejection` check the arguments and output. |
| Submit the current TeamF1 token for each Add and Save. Stop on missing tokens, rejected saves, or unexpected readback. | `CentrumClient.submit` and `save` handle forms. The offline DHCP and firewall cases cover stale settings and disabled rules. |
| Report automatic channels even when the channel number looks fixed. Verify both requested bands after a write. | `rpc_save` propagates failures. `check_radio` compares the request with the AP response. The AP channel tests replay `Auto - 149` and `Auto - 1`. |
| Distinguish router settings from client observations. An absent IPv6 lease or UDP reply leaves the network policy unverified. | Both `verify` commands call `host_check.py`. The host and saved-settings tests cover proxy DNS, absent prefixes, and timeouts. |
