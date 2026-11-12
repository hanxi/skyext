using UnityEngine;

namespace Skyext.Client.Unity
{
    // Construct and bind the session on Unity's main thread to capture its SynchronizationContext.
    public sealed class SessionLifecycle : MonoBehaviour
    {
        public SessionClient Session { get; set; }
        public bool CloseOnDestroy { get; set; } = true;

        private void OnApplicationPause(bool paused)
        {
            if (!paused) Session?.Reconnect();
        }

        private void OnApplicationFocus(bool focused)
        {
            if (focused) Session?.Reconnect();
        }

        private void OnDestroy()
        {
            if (CloseOnDestroy) Session?.Dispose();
        }
    }
}
