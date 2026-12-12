import { Component, type ErrorInfo, type ReactNode } from 'react';

// A render error anywhere below would otherwise unmount the whole dashboard and leave a
// blank page. Events are still being recorded by the server, so a reload loses nothing.
export default class ErrorBoundary extends Component<{ children: ReactNode }, { error: Error | null }> {
  state: { error: Error | null } = { error: null };

  static getDerivedStateFromError(error: Error) {
    return { error };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error('agent-monitor: render error', error, info.componentStack);
  }

  render() {
    const { error } = this.state;
    if (!error) return this.props.children;
    return (
      <div className="crash" role="alert">
        <h1>The dashboard hit an error</h1>
        <p>Your sessions are still being recorded — reloading brings everything back.</p>
        <pre className="mono">{error.message}</pre>
        <div className="crash-actions">
          <button className="crash-btn" onClick={() => location.reload()}>
            Reload
          </button>
          <button className="crash-btn" onClick={() => this.setState({ error: null })}>
            Try again
          </button>
        </div>
      </div>
    );
  }
}
