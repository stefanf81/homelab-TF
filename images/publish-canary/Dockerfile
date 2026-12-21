# Canary for .github/workflows/publish-image.yaml, published by
# .github/workflows/publish-canary.yaml whenever the publication chain changes
# on main. Never deployed: no Kyverno policy, Deployment or Renovate image rule
# names ghcr.io/<owner>/publish-canary.
#
# Only the base image: the point is to push, scan, sign, attest, verify and tag
# a real image, not to ship anything. Each build gets a new digest (the
# metadata-action labels carry the commit and build time), so every run signs
# and attests a digest that has never been signed before.
#
# Same distroless base as the WAF image; Renovate moves the digest.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
