# Mounted into Dawarich as config/initializers/zz_mcp_quiet.rb.
#
# When a Claude (MCP) request fails, Dawarich 1.26.1 logs the full error message. Database
# errors can quote the search text, and container logs are readable by claude-dev. This
# logs only the kind of error instead. location/test/mcp.sh checks the result.
MCP.configure do |config|
  config.exception_reporter = lambda do |exception, _context|
    Rails.logger.error("MCP request failed: #{exception.class}")
  end
end
