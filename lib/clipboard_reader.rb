# frozen_string_literal: true

require 'fiddle/import'
require 'fileutils'
require 'tmpdir'
require_relative 'settings'

module Sulinecad
  # 读取 Windows 剪贴板里的 AutoCAD 图形，落地成一个可导入的 DWG 文件。
  # AutoCAD 复制时提供 "AutoCAD.r22" 格式：一段 UTF-16 文本流，含临时 DWG
  # 路径与原始 DWG 路径。临时文件随时可能被 AutoCAD 清理，所以这里先读进
  # 内存再复制到自己的临时目录，保证导入时文件一定存在。
  module ClipboardReader
    CAD_FORMAT = 'AutoCAD.r22'
    CF_UNICODETEXT = 13
    CF_HDROP = 15

    # 复制出来的 DWG 放在设置里的缓存目录，和 AutoCAD 的临时文件解耦。
    def self.work_dir
      File.join(Settings.cache_dir, 'sulinecad_paste')
    end

    module Win32
      extend Fiddle::Importer
      dlload 'user32.dll', 'kernel32.dll'
      extern 'int OpenClipboard(void*)'
      extern 'int CloseClipboard()'
      extern 'unsigned int RegisterClipboardFormatW(char*)'
      extern 'void* GetClipboardData(unsigned int)'
      extern 'void* GlobalLock(void*)'
      extern 'int GlobalUnlock(void*)'
      extern 'size_t GlobalSize(void*)'
    end

    Source = Struct.new(:path, :origin_path, :candidates)

    def self.supported?
      Sketchup.respond_to?(:platform) && Sketchup.platform == :platform_win
    rescue StandardError
      false
    end

    # 剪贴板里是否有可用的 DWG（不复制、不导入，只做快速判断）。
    def self.available?
      return false unless supported?

      candidate_paths.any? { |path| File.file?(path) }
    rescue StandardError
      false
    end

    # 返回 Source（path 为稳定副本，origin_path 为剪贴板里记录的原始路径）；
    # 剪贴板没有可用 DWG 时返回 nil。
    def self.fetch_dwg
      return nil unless supported?

      candidates = candidate_paths
      candidates.each do |origin|
        next unless File.file?(origin)

        bytes = read_bytes(origin)
        next if bytes.nil? || bytes.bytesize < 64

        copy = write_stable_copy(origin, bytes)
        return Source.new(copy, origin, candidates) if copy
      end
      nil
    rescue StandardError
      nil
    end

    # 剪贴板里记录的所有 DWG 路径，按可信度排序：
    # AutoCAD.r22 文本流 → CF_HDROP 文件列表 → CF_UNICODETEXT 纯文本。
    def self.candidate_paths
      paths = []
      paths.concat(auto_cad_paths)
      paths.concat(hdrop_paths)
      text_path = unicode_text_path
      paths << text_path if text_path
      paths.uniq
    end

    def self.auto_cad_paths
      raw = read_format(CAD_FORMAT)
      return [] if raw.nil?

      text = decode_utf16(raw)
      text.split("\u0000").map(&:strip).select { |part| dwg_path?(part) }
    rescue StandardError
      []
    end

    def self.hdrop_paths
      data = read_format_id(CF_HDROP)
      return [] if data.nil? || data.bytesize < 20

      offset = data[0, 4].unpack1('V')
      wide = data[16, 4].unpack1('V')
      return [] if offset.zero? || offset >= data.bytesize

      body = data[offset..-1]
      text = if wide.to_i.zero?
               body.dup.force_encoding('CP936')
                   .encode('UTF-8', invalid: :replace, undef: :replace)
             else
               decode_utf16(body)
             end
      text.split("\u0000").map(&:strip).select { |part| dwg_path?(part) }
    rescue StandardError
      []
    end

    def self.unicode_text_path
      data = read_format_id(CF_UNICODETEXT)
      return nil if data.nil?

      text = decode_utf16(data).strip
      dwg_path?(text) && File.file?(text) ? text : nil
    rescue StandardError
      nil
    end

    def self.dwg_path?(value)
      return false if value.nil? || value.empty? || value.length > 1024

      value.match?(/\.dwg\z/i) && value.match?(%r{[\\/]})
    end

    def self.decode_utf16(bytes)
      bytes.dup.force_encoding('UTF-16LE')
           .encode('UTF-8', invalid: :replace, undef: :replace)
    end

    # 读取指定名称的剪贴板格式，返回原始字节；没有则 nil。
    def self.read_format(name)
      buffer = name.encode('UTF-16LE').b + "\x00\x00".b
      read_format_id(Win32.RegisterClipboardFormatW(buffer))
    end

    def self.read_format_id(format_id)
      return nil if format_id.to_i.zero?
      return nil if Win32.OpenClipboard(0).to_i.zero?

      begin
        handle = Win32.GetClipboardData(format_id)
        return nil if handle.to_i.zero?

        pointer = Win32.GlobalLock(handle)
        return nil if pointer.to_i.zero?

        size = Win32.GlobalSize(handle).to_i
        return nil if size <= 0

        data = Fiddle::Pointer.new(pointer)[0, size]
        Win32.GlobalUnlock(handle)
        data
      ensure
        Win32.CloseClipboard
      end
    end

    def self.read_bytes(path)
      File.binread(path)
    rescue StandardError
      nil
    end

    # 把字节写到稳定目录，文件名沿用原 DWG 名，重名时加序号。
    def self.write_stable_copy(origin, bytes)
      FileUtils.mkdir_p(work_dir)
      base = File.basename(origin, '.*').gsub(/[^\p{Word}\-]+/u, '_')
      base = 'cad' if base.empty?
      target = File.join(work_dir, "#{base}.dwg")
      index = 1
      while File.exist?(target)
        index += 1
        target = File.join(work_dir, "#{base}_#{index}.dwg")
      end
      File.binwrite(target, bytes)
      prune_work_dir
      target
    rescue StandardError
      nil
    end

    # 只保留最近 20 份 DWG 副本，避免临时目录无限增长。
    def self.prune_work_dir(keep = 20)
      files = Dir.glob(File.join(work_dir, '*.dwg')).select { |path| File.file?(path) }
      return if files.length <= keep

      files.sort_by { |path| File.mtime(path) }.first(files.length - keep).each do |path|
        File.delete(path) rescue nil
      end
    rescue StandardError => e
      DebugLog.log("ClipboardReader prune failed: #{e.message}")
    end
  end
end
