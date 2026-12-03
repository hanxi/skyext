namespace Skyext.Client
{
    // Observational status only: stages can advance while a snapshot is read.
    // No request bodies, account credentials or nonce values are exposed.
    public sealed class SessionDiagnostics
    {
        public string Supervisor
        {
            get; internal set;
        }
        public string Reader
        {
            get; internal set;
        }
        public string Sender
        {
            get; internal set;
        }
        public string SupervisorTask
        {
            get; internal set;
        }
        public string SupervisorFault
        {
            get; internal set;
        }
        public bool Online
        {
            get; internal set;
        }
        public bool Closing
        {
            get; internal set;
        }
        public bool ConnectionCancelled
        {
            get; internal set;
        }
        public int PendingRequests
        {
            get; internal set;
        }
    }
}
