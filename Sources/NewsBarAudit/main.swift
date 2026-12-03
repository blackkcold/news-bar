import Foundation
import NewsBar

// Read-only audit of stored research records. It never writes to the store:
// records are decoded and replayed in memory only. See
// `ResearchVerificationAudit` for the rules and the header that states this.
let status = runNewsBarAudit(arguments: CommandLine.arguments)
exit(status)
