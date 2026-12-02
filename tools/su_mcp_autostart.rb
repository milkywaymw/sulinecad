# 放到 SketchUp 的 Plugins 目录（命名排序需在 su_mcp.rb 之后，例如 zz_su_mcp_autostart.rb）。
# 作用：SketchUp 启动后自动开启 su_mcp 服务（127.0.0.1:9876），便于开发调试。
UI.start_timer(2, false) do
  begin
    server = SU_MCP.instance_variable_get(:@server)
    server.start if server && !server.instance_variable_get(:@running)
  rescue StandardError => e
    puts "su_mcp autostart failed: #{e.message}"
  end
end
