# shellcheck shell=bash
# ==============================================================================
# 90_main.sh — Точка входа оркестратора
# ==============================================================================

main() {
    parse_cli_args "$@"
    init_runtime_workspace
    detect_control_node
    ensure_control_deps

    case "$ACTION_MODE" in
        apply)
            run_module_1
            run_module_2
            if [[ -z "$ONLY_NODE" ]]; then
                run_self_check
                show_remote_defense_outputs
                if [[ "${AUTO_WIPE:-1}" == "1" ]]; then
                    sleep 2
                    run_wipe_traces
                else
                    show_defense_outputs
                fi
            fi
            ;;
        mod1)
            run_module_1
            ;;
        mod2)
            run_module_2
            ;;
        check)
            run_self_check
            ;;
        show)
            show_defense_outputs
            ;;
        reset)
            run_lab_reset
            ;;
        wipe)
            run_wipe_traces
            ;;
        *)
            die "Неизвестный режим: ${ACTION_MODE}"
            ;;
    esac
}

main "$@"
