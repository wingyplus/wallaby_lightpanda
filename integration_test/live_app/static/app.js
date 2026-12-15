const Hooks = {
  Mounted: {
    mounted() {
      this.el.textContent = "Hook mounted";
      this.pushEvent("hook_mounted", {});
    }
  }
};

const csrfToken = document
  .querySelector("meta[name='csrf-token']")
  .getAttribute("content");

window.liveSocket = new LiveView.LiveSocket("/live", Phoenix.Socket, {
  params: {_csrf_token: csrfToken},
  hooks: Hooks
});
// LiveView logs every diff on localhost unless told not to.
window.liveSocket.disableDebug();
window.liveSocket.connect();
