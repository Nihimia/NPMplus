# Transitional image: official NPMplus 2026-11-18-r1, plus
#  - npmplus-revert, which reverts an installation upgraded to the develop build wrongly released as
#    2026-10-22-r1 (version 2026-10-22-r1-4deba11-2.16.0), possibly followed by :develop up to ae6589f
#    (2026-11-20), to the state 2026-11-18-r1 expects;
#  - a one-time conversion of the argon2id password hashes written by that build back to bcrypt.
# Once the revert is done and every account logged in once, switch back to the official image.
FROM docker.io/zoeyvid/npmplus:2026-11-18-r1@sha256:de97158ec24f463ce2b7fe6bbac58afe0ee9f4e2eb6beed380b9af041b1abcf6

# auth.js = /app/models/auth.js of 2026-11-18-r1 with auth-transition.patch applied (the image has no patch tool)
COPY --chmod=644 auth.js /tmp/auth.js
RUN echo "0821b6f8b247c0c1a3d791a908d9330a947bdf4d73412b6765327053ac343928  /app/models/auth.js" | sha256sum -c - && \
    echo "67af3d8ab1377f11d938bdbd440970c885d0fe86db6e9b4f9d645ca255ac1c4a  /tmp/auth.js" | sha256sum -c - && \
    mv /tmp/auth.js /app/models/auth.js

COPY revert/ /usr/local/share/npmplus-revert/
COPY --chmod=755 npmplus-revert-entrypoint.sh /usr/local/bin/npmplus-revert-entrypoint.sh
RUN node --check /usr/local/share/npmplus-revert/revert-dev.mjs && \
    node --check /usr/local/share/npmplus-revert/schema.mjs && \
    node --check /app/models/auth.js

LABEL org.opencontainers.image.title="NPMplus 2026-11-18-r1 + revert of the 2026-10-22-r1 dev build" \
      org.opencontainers.image.description="Transitional image: reverts an NPMplus installation upgraded to the develop build wrongly released as 2026-10-22-r1 back to 2026-11-18-r1, then runs 2026-11-18-r1."

ENTRYPOINT ["tini", "--", "npmplus-revert-entrypoint.sh"]
