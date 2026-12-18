;;; mcp-server-transport-tcp.el --- TCP Socket Transport -*- lexical-binding: t; -*-

;; Copyright (C) 2025

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; This module implements localhost TCP socket transport for the MCP server.
;; It allows multiple clients to connect simultaneously via TCP sockets,
;; providing cross-platform support (including Windows where Unix domain
;; sockets are unavailable).

;;; Code:

(require 'mcp-server-transport)
(require 'cl-lib)

;;; Customization

(defcustom mcp-server-tcp-host "127.0.0.1"
  "Host address to bind the TCP MCP server to."
  :type 'string
  :group 'mcp-server)

(defcustom mcp-server-tcp-port 9999
  "Port number to bind the TCP MCP server to.
Use 0 to let the operating system assign an ephemeral port."
  :type 'integer
  :group 'mcp-server)

(defcustom mcp-server-tcp-allow-non-loopback nil
  "Whether to allow binding the TCP server to non-loopback addresses.
When nil (the default), only \"127.0.0.1\", \"localhost\", and \"::1\"
are permitted."
  :type 'boolean
  :group 'mcp-server)

;;; TCP Transport Logging

(defun mcp-server-transport-tcp--log (level message &rest args)
  "Log MESSAGE with LEVEL and ARGS if debugging is enabled."
  (when (and (boundp 'mcp-server-debug) mcp-server-debug)
    (let ((formatted-message (apply #'format message args)))
      (message "[MCP TCP %s] %s" level formatted-message))))

(defun mcp-server-transport-tcp--debug (message &rest args)
  "Log debug MESSAGE with ARGS."
  (apply #'mcp-server-transport-tcp--log "DEBUG" message args))

(defun mcp-server-transport-tcp--info (message &rest args)
  "Log info MESSAGE with ARGS."
  (apply #'mcp-server-transport-tcp--log "INFO" message args))

(defun mcp-server-transport-tcp--error (message &rest args)
  "Log error MESSAGE with ARGS."
  (apply #'mcp-server-transport-tcp--log "ERROR" message args))

;;; Variables

(defvar mcp-server-transport-tcp--server-process nil
  "The TCP socket server process.")

(defvar mcp-server-transport-tcp--port nil
  "Actual bound port number for the TCP server.")

(defvar mcp-server-transport-tcp--host nil
  "Host address for the TCP server.")

(defvar mcp-server-transport-tcp--clients (make-hash-table :test 'equal)
  "Hash table of connected clients: client-id -> (process . line-buffer).")

(defvar mcp-server-transport-tcp--message-handler nil
  "Function to handle incoming messages.")

(defvar mcp-server-transport-tcp--running nil
  "Whether the TCP transport is running.")

;;; Client Management

(defun mcp-server-transport-tcp--add-client (client-id process)
  "Add CLIENT-ID with PROCESS to the client table."
  (puthash client-id
           (cons process (mcp-server-transport--create-line-buffer))
           mcp-server-transport-tcp--clients))

(defun mcp-server-transport-tcp--remove-client (client-id)
  "Remove CLIENT-ID from the client table."
  (remhash client-id mcp-server-transport-tcp--clients))

(defun mcp-server-transport-tcp--get-client (client-id)
  "Get client data for CLIENT-ID."
  (gethash client-id mcp-server-transport-tcp--clients))

(defun mcp-server-transport-tcp--find-client-by-process (process)
  "Find client ID for PROCESS."
  (let ((client-id nil))
    (maphash (lambda (id client-data)
               (when (eq (car client-data) process)
                 (setq client-id id)))
             mcp-server-transport-tcp--clients)
    client-id))

(defun mcp-server-transport-tcp--update-client-buffer (client-id new-buffer)
  "Update line buffer for CLIENT-ID to NEW-BUFFER."
  (let ((client-data (mcp-server-transport-tcp--get-client client-id)))
    (when client-data
      (puthash client-id (cons (car client-data) new-buffer)
               mcp-server-transport-tcp--clients))))

;;; Process Handlers

(defun mcp-server-transport-tcp--server-filter (_process string)
  "Handle incoming data on server process with STRING."
  ;; For TCP servers, new connections are handled via sentinel
  (mcp-server-transport-tcp--debug "Unexpected data on server process: %s" string))

(defun mcp-server-transport-tcp--server-sentinel (process event)
  "Handle server PROCESS sentinel EVENT."
  (cond
   ;; New connection
   ((string-match "open.*" event)
    (mcp-server-transport-tcp--handle-new-connection process))
   ;; Server process terminated unexpectedly
   ((memq (process-status process) '(exit signal))
    (mcp-server-transport-tcp--error "TCP server process terminated: %s" event)
    (mcp-server-transport-tcp--stop)
    ;; Notify main server that transport died
    (when (boundp 'mcp-server-running)
      (setq mcp-server-running nil)))
   ;; Other events
   (t
    (mcp-server-transport-tcp--debug "TCP server process event: %s" event))))

(defun mcp-server-transport-tcp--client-filter (process string)
  "Handle incoming data from client PROCESS with STRING."
  (let ((client-id (mcp-server-transport-tcp--find-client-by-process process)))
    (when client-id
      (let* ((client-data (mcp-server-transport-tcp--get-client client-id))
             (old-buffer (cdr client-data))
             (new-buffer (mcp-server-transport--process-buffer-lines
                          old-buffer
                          string
                          (lambda (line)
                            (mcp-server-transport-tcp--process-message client-id line)))))
        (mcp-server-transport-tcp--update-client-buffer client-id new-buffer)))))

(defun mcp-server-transport-tcp--client-sentinel (process event)
  "Handle client PROCESS sentinel EVENT."
  (let ((client-id (mcp-server-transport-tcp--find-client-by-process process)))
    (when client-id
      (mcp-server-transport-tcp--info "Client %s disconnected: %s" client-id (string-trim event))
      (mcp-server-transport-tcp--remove-client client-id))))

(defun mcp-server-transport-tcp--handle-new-connection (client-process)
  "Handle new connection from CLIENT-PROCESS."
  (let ((client-id (mcp-server-transport--generate-client-id)))
    (mcp-server-transport-tcp--info "New TCP client connected: %s" client-id)

    ;; Set up client process
    (set-process-filter client-process #'mcp-server-transport-tcp--client-filter)
    (set-process-sentinel client-process #'mcp-server-transport-tcp--client-sentinel)
    (set-process-coding-system client-process 'utf-8-unix 'utf-8-unix)
    ;; Don't prompt about this connection when Emacs exits.
    (set-process-query-on-exit-flag client-process nil)

    ;; Add to client table
    (mcp-server-transport-tcp--add-client client-id client-process)

    client-id))

;;; Message Processing

(defun mcp-server-transport-tcp--process-message (client-id line)
  "Process a message LINE from CLIENT-ID."
  (condition-case err
      (let ((message (mcp-server-transport--parse-json-rpc line)))
        (mcp-server-transport--validate-json-rpc message)

        ;; Pass message to handler with client-id
        (when mcp-server-transport-tcp--message-handler
          (funcall mcp-server-transport-tcp--message-handler message client-id)))
    (error
     (mcp-server-transport-tcp--error "Error processing message from %s: %s" client-id (error-message-string err))
     ;; Send error response to client
     (mcp-server-transport-tcp--send-error-to-client
      client-id nil -32700 "Parse error" (error-message-string err)))))

(defun mcp-server-transport-tcp--send-error-to-client (client-id id code message &optional _data)
  "Send error response to CLIENT-ID with ID, CODE, MESSAGE and optional DATA."
  ;; Send simple hard-coded error to avoid any recursion issues
  (let* ((client-data (mcp-server-transport-tcp--get-client client-id))
         (process (car client-data)))
    (when (and process (eq (process-status process) 'open))
      (let ((simple-error (format "{\"jsonrpc\":\"2.0\",\"id\":%s,\"error\":{\"code\":%d,\"message\":\"%s\"}}\n"
                                  (cond
                                   ((numberp id) (number-to-string id))
                                   ((stringp id) (json-serialize id))
                                   (t "null"))
                                  code
                                  message)))
        (process-send-string process simple-error)))))

(defun mcp-server-transport-tcp--send-to-client (client-id message)
  "Send MESSAGE to CLIENT-ID."
  (let* ((client-data (mcp-server-transport-tcp--get-client client-id))
         (process (car client-data)))
    (when (and process (eq (process-status process) 'open))
      (condition-case err
          (let ((json-string (mcp-server-transport--format-json-rpc message)))
            (process-send-string process (concat json-string "\n")))
        (error
         (mcp-server-transport-tcp--error "Critical error sending message to client %s: %s"
                                          client-id (error-message-string err))
         ;; Send minimal error response to avoid recursion
         (condition-case err2
             (let ((simple-error "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"Internal error\"}}\n"))
               (process-send-string process simple-error))
           (error
            (mcp-server-transport-tcp--error "Failed to send even simple error response: %s" (error-message-string err2)))))))))

;;; Transport Implementation

(defun mcp-server-transport-tcp--start (message-handler &optional host port)
  "Start TCP socket server with MESSAGE-HANDLER at optional HOST and PORT."
  (when mcp-server-transport-tcp--running
    (error "TCP transport is already running"))

  (let ((bind-host (or host mcp-server-tcp-host))
        (bind-port (or port mcp-server-tcp-port)))

    (unless (or mcp-server-tcp-allow-non-loopback
                (member bind-host '("127.0.0.1" "localhost" "::1")))
      (error "Refusing to bind TCP server to non-loopback host %s (set `mcp-server-tcp-allow-non-loopback' to allow)"
             bind-host))

    (setq mcp-server-transport-tcp--message-handler message-handler)
    (clrhash mcp-server-transport-tcp--clients)

    (condition-case err
        (progn
          (setq mcp-server-transport-tcp--server-process
                (make-network-process
                 :name "emacs-mcp-tcp-server"
                 :family (if (string= bind-host "::1") 'ipv6 'ipv4)
                 :host bind-host
                 :service bind-port
                 :server t
                 :noquery t
                 :filter #'mcp-server-transport-tcp--server-filter
                 :sentinel #'mcp-server-transport-tcp--server-sentinel
                 :coding 'utf-8-unix))

          (set-process-query-on-exit-flag mcp-server-transport-tcp--server-process nil)

          (setq mcp-server-transport-tcp--host bind-host)
          (setq mcp-server-transport-tcp--port
                (process-contact mcp-server-transport-tcp--server-process :service))
          (setq mcp-server-transport-tcp--running t)
          (mcp-server-transport-tcp--info "TCP MCP server started at %s:%d"
                                          mcp-server-transport-tcp--host
                                          mcp-server-transport-tcp--port))

      (error
       (when (processp mcp-server-transport-tcp--server-process)
         (delete-process mcp-server-transport-tcp--server-process))
       (setq mcp-server-transport-tcp--server-process nil)
       (setq mcp-server-transport-tcp--host nil)
       (setq mcp-server-transport-tcp--port nil)
       (setq mcp-server-transport-tcp--running nil)
       (setq mcp-server-transport-tcp--message-handler nil)
       (error "Failed to start TCP server: %s" (error-message-string err))))))

(defun mcp-server-transport-tcp--stop ()
  "Stop the TCP socket server."
  (when mcp-server-transport-tcp--running

    ;; Close all client connections
    (maphash (lambda (_client-id client-data)
               (let ((process (car client-data)))
                 (when (processp process)
                   (delete-process process))))
             mcp-server-transport-tcp--clients)
    (clrhash mcp-server-transport-tcp--clients)

    ;; Close server process
    (when (processp mcp-server-transport-tcp--server-process)
      (delete-process mcp-server-transport-tcp--server-process))
    (setq mcp-server-transport-tcp--server-process nil)

    (setq mcp-server-transport-tcp--host nil)
    (setq mcp-server-transport-tcp--port nil)
    (setq mcp-server-transport-tcp--running nil)
    (setq mcp-server-transport-tcp--message-handler nil)

    (mcp-server-transport-tcp--info "TCP MCP server stopped")))

(defun mcp-server-transport-tcp--send (client-id message)
  "Send MESSAGE to CLIENT-ID."
  (mcp-server-transport-tcp--send-to-client client-id message))

(defun mcp-server-transport-tcp--send-raw (client-id json-string)
  "Send raw JSON-STRING to CLIENT-ID over TCP socket."
  (let* ((client-data (mcp-server-transport-tcp--get-client client-id))
         (process (car client-data)))
    (when (and process (eq (process-status process) 'open))
      (condition-case err
          (process-send-string process (concat json-string "\n"))
        (error
         (mcp-server-transport-tcp--error "Error sending raw message to client %s: %s"
                                          client-id (error-message-string err)))))))

(defun mcp-server-transport-tcp--status ()
  "Get status of TCP transport."
  `((running . ,mcp-server-transport-tcp--running)
    (host . ,mcp-server-transport-tcp--host)
    (port . ,mcp-server-transport-tcp--port)
    (client-count . ,(hash-table-count mcp-server-transport-tcp--clients))
    (server-process . ,(when mcp-server-transport-tcp--server-process
                         (process-status mcp-server-transport-tcp--server-process)))))

(defun mcp-server-transport-tcp--list-clients ()
  "List all connected TCP clients."
  (let ((clients '()))
    (maphash (lambda (client-id client-data)
               (let ((process (car client-data)))
                 (push `((id . ,client-id)
                         (status . ,(process-status process))
                         (name . ,(process-name process)))
                       clients)))
             mcp-server-transport-tcp--clients)
    clients))

(defun mcp-server-transport-tcp--disconnect-client (client-id)
  "Disconnect TCP CLIENT-ID."
  (let* ((client-data (mcp-server-transport-tcp--get-client client-id))
         (process (car client-data)))
    (when process
      (delete-process process)
      (mcp-server-transport-tcp--remove-client client-id)
      t)))

;;; Transport Registration

(defun mcp-server-transport-tcp-register ()
  "Register the TCP socket transport."
  (mcp-server-transport-register
   "tcp"
   (make-mcp-server-transport
    :name "TCP Socket"
    :start-fn #'mcp-server-transport-tcp--start
    :stop-fn #'mcp-server-transport-tcp--stop
    :send-fn #'mcp-server-transport-tcp--send
    :send-raw-fn #'mcp-server-transport-tcp--send-raw
    :status-fn #'mcp-server-transport-tcp--status
    :list-clients-fn #'mcp-server-transport-tcp--list-clients
    :disconnect-client-fn #'mcp-server-transport-tcp--disconnect-client)))

;; Register on load
(mcp-server-transport-tcp-register)

;;; Utility Functions

(defun mcp-server-transport-tcp-address ()
  "Get the current TCP server address as \"HOST:PORT\", or nil if not running."
  (when (and mcp-server-transport-tcp--running
             mcp-server-transport-tcp--host
             mcp-server-transport-tcp--port)
    (format "%s:%d" mcp-server-transport-tcp--host mcp-server-transport-tcp--port)))

(provide 'mcp-server-transport-tcp)

;;; mcp-server-transport-tcp.el ends here
