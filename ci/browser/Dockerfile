# The admin pages' browser tests (admin.js): Playwright with its Chromium,
# pinned; built once on the CI host and kept (ci/browser/test.sh).
FROM mcr.microsoft.com/playwright:v1.49.0-noble
WORKDIR /t
RUN npm init -y > /dev/null && npm install --no-audit --no-fund playwright@1.49.0
COPY admin.js /t/admin.js
CMD ["node", "/t/admin.js"]
