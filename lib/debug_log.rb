# frozen_string_literal: true

require 'tmpdir'
require 'fileutils'
require_relative 'settings'

module Sulinecad
  # 调试日志：写入缓存目录（默认系统临时目录），便于事后查看生成过程。
  module DebugLog
    def self.path
      File.join(Settings.cache_dir, 'sulinecad_debug.log')
    end

    def self.log(message)
      path = self.path
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, 'a') do |file|
        file.puts "[#{Time.now.strftime('%Y-%m-%d %H:%M:%S')}] #{message}"
      end
    rescue StandardError
      nil # 日志失败不应影响插件主流程
    end
  end
end
