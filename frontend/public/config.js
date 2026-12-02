// Runtime configuration for the PropBot dashboard.
// Edit BACKEND_URL after deployment — no rebuild needed.
// There is deliberately NO token here: the owner logs in with ID +
// password on the login page, and the backend hands the token to that
// session only.
window.APP_CONFIG = {
  BACKEND_URL: "https://prop-bot-production-16a20bde.up.railway.app",
};
