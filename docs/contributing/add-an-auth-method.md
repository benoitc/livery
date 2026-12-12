# Add an authentication method

Livery's authentication lives in `src/auth/`: verifying a caller
(bearer tokens, JWT, introspection, DPoP, client certificates), signing
a user in (OpenID Connect, sessions, passkeys, one-time codes), and
getting tokens to call other services. Read this page before you add a
method or change how one decides who gets in. It is the part of Livery
where a mistake lets someone through, so it asks for more care than the
rest.

## Before you write code

1. Find the spec. Every method Livery implements is in the
   [Specifications](https://github.com/benoitc/livery/blob/main/AGENTS.md#specifications) table of `AGENTS.md`,
   with its modules. Read the current version of the spec, including the
   RFCs that update it, and the security considerations section.
2. Read [SECURITY.md](https://github.com/benoitc/livery/blob/main/SECURITY.md). A request accepted without the
   authentication the configuration asks for is a security issue; how
   Livery answers a well-formed request is usually a plain bug. The line
   between the two decides how the change is handled.
3. Read [Authentication](../concepts/authentication.md) for how the
   families fit and where state lives.
4. Find the family in the [code map](code-map.md#authentication), and the
   module closest to what you want. A new check on a bearer token, for
   example, sits next to `livery_auth_bearer` and `livery_auth_stepup`;
   a new sign-in flow next to `livery_auth_login`.

## Write it

- A check that runs on every request is a middleware (`call/3`), like
  `livery_auth_bearer`. Code the application calls from its own handler
  (a callback endpoint, a registration step) is a plain module, like
  `livery_auth_passkey`.
- Anything that must be remembered across requests (used proofs,
  sessions, challenges) goes behind a store behaviour with an ETS default
  owned by `livery_sup`, like `livery_auth_session_store` and
  `livery_auth_session_ets`, so a cluster can plug in a shared store.
- Calls to an authorization server go through `livery_client`, never
  straight to hackney.
- Refuse by default: an unknown algorithm, a missing claim or a store
  error is a refusal, never a pass.

## Test it

Add `test/livery_auth_<name>_tests.erl`. For each rule the spec states,
write a test that is refused when the rule is broken and only then, so it
cannot pass because the call crashed or because another check refused it
first. `livery_auth_conformance_tests` shows the pattern for tokens:
every algorithm, key selection, claim and header case.

If the method changes what a client sees on the wire, add a journey to
`livery_parity_SUITE` (see `oidc_backchannel_logout`).

## Document it

- The spec and section in the module doc, and a row in the
  Specifications table of `AGENTS.md`.
- Anything Livery knowingly does differently from the spec, with the
  reason, in the Known deviations table of `AGENTS.md` and in the module
  doc. A deviation not listed there is a bug.
- A guide in `docs/guides/`, listed in the "Authentication and sessions"
  part of `docs/README.md`.
