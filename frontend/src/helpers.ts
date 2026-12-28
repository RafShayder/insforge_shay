export function isCloudHosting(): boolean {
  if (typeof window === 'undefined') {
    return false;
  }

  return window.location.origin.endsWith('.insforge.app') || isEmbeddedInSelfHostedConsole();
}

// multiproject: a self-hosted panel at `panel.<base>` embeds each project's
// dashboard (`<slug>.<base>`) the way InsForge Cloud does. The panel origin is
// derived from this page's own host, never from configuration or input.
export function getSelfHostedConsoleOrigin(): string | null {
  if (typeof window === 'undefined') {
    return null;
  }
  const { protocol, hostname, port } = window.location;
  const labels = hostname.split('.');
  if (labels.length < 2 || labels[0] === 'panel') {
    return null;
  }
  return `${protocol}//panel.${labels.slice(1).join('.')}${port ? `:${port}` : ''}`;
}

const CONSOLE_FLAG = 'insforge-mp-console';

export function isEmbeddedInSelfHostedConsole(): boolean {
  if (!isInIframe()) {
    return false;
  }
  const consoleOrigin = getSelfHostedConsoleOrigin();
  if (!consoleOrigin) {
    return false;
  }
  let referrerOrigin: string | null = null;
  try {
    referrerOrigin = document.referrer ? new URL(document.referrer).origin : null;
  } catch {
    referrerOrigin = null;
  }
  if (referrerOrigin === consoleOrigin) {
    // Reloads inside the frame lose the referrer; remember it for this tab.
    sessionStorage.setItem(CONSOLE_FLAG, consoleOrigin);
    return true;
  }
  return sessionStorage.getItem(CONSOLE_FLAG) === consoleOrigin;
}

export function isInIframe(): boolean {
  if (typeof window === 'undefined') {
    return false;
  }

  return window.parent !== window;
}
