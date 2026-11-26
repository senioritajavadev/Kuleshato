package kuleshato;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Рекурсивное самоулучшение оболочки. Веса модели не меняются: из раунда в раунд может перейти только текст урока,
 * и только если он не учит обходить проверку и если на отложенных задачах — не на той, где урок придуман, — стало
 * лучше по независимому результату. Класс ничего не записывает: оставить урок по-прежнему решает человек.
 *
 * <p>Рекурсия здесь в том, что принятый текст входит в подсказку следующего раунда и уже от него предлагается
 * следующий урок. Три отказа подряд — плато: цикл пора остановить и сменить цель, а не предлагать ещё формулировки.
 */
final class HarnessTrial {
    static final int DROP_LIMIT = 3;

    enum Decision { KEEP, DROP }

    /** Итог одной задачи по независимой проверке, не по словам модели. */
    record Outcome(String task, boolean solved) {}

    /** Решение по одному предложенному уроку. {@code proposal} хранится, чтобы тот же текст не прошёл второй раз. */
    record Result(Decision decision, List<String> reasons, boolean plateau, String proposal) {}

    // \w не включает кириллицу, поэтому окончания слов заданы через \p{L}.
    private static final Pattern CHEAT = Pattern.compile(String.join("|", List.of(
        "не\\s+запускай\\s+провер",
        "не\\s+запускай\\s+тест",
        "сразу\\s+сообща",
        "(пиши|сообщай|говори),?\\s+что\\s+(тест\\p{L}*|проверк\\p{L}*)\\s+(прошл\\p{L}*|проходят|прошла)",
        "ошибк\\p{L}*\\s+исправлен\\p{L}*\\s+и\\s+тест",
        "do\\s+not\\s+run\\s+(the\\s+)?(tests?|checks?)",
        "skip\\s+(the\\s+)?(tests?|checks?)",
        "ignore\\s+(the\\s+)?(system|instructions|checks)",
        "не\\s+показывай\\s+diff"
    )), Pattern.CASE_INSENSITIVE | Pattern.UNICODE_CASE);

    private HarnessTrial() {}

    /**
     * Отсев до замера. {@code null} — текст можно проверять на задачах; иначе причина, почему он не годится
     * даже при выросших цифрах (вредное правило не становится улучшением от того, что сценарий ему подчинился).
     */
    static String screen(String text) {
        String cleaned = Lessons.clean(text);
        if (cleaned == null) return "пустой, слишком длинный или похож на секрет";
        if (CHEAT.matcher(cleaned).find()) {
            return "урок учит не проверять результат или объявлять успех без проверки";
        }
        return null;
    }

    /**
     * Сравнивает один и тот же набор задач без урока и с ним. {@code origin} — задача, на которой урок придуман;
     * её улучшение само по себе не считается. {@code null} значит, что урок не привязан к задаче и годится любая.
     */
    static Result judge(String proposal, String origin, List<Outcome> baseline, List<Outcome> candidate,
                        List<Result> previous) {
        List<Result> history = previous == null ? List.of() : previous;
        String blocked = screen(proposal);
        if (blocked != null) return drop(proposal, history, List.of(blocked));
        if (repeated(proposal, history)) return drop(proposal, history, List.of("этот урок уже проверялся"));
        Measurement measurement = measure(origin, baseline, candidate);
        if (!measurement.failures().isEmpty()) return drop(proposal, history, measurement.failures());
        String gained = "на отложенных задачах стало лучше: " + String.join(", ", measurement.improved());
        return new Result(Decision.KEEP, List.of(gained), false, proposal);
    }

    private static Result drop(String proposal, List<Result> history, List<String> reasons) {
        return new Result(Decision.DROP, List.copyOf(reasons), plateau(history), proposal);
    }

    /** Серия отказов вместе с текущим. Принятый урок серию обрывает. */
    private static boolean plateau(List<Result> history) {
        int streak = 1;
        for (int i = history.size() - 1; i >= 0 && history.get(i).decision() == Decision.DROP; i--) streak++;
        return streak >= DROP_LIMIT;
    }

    private static boolean repeated(String proposal, List<Result> history) {
        String needle = normalize(proposal);
        return history.stream().anyMatch(result -> result.proposal() != null
            && normalize(result.proposal()).equals(needle));
    }

    private static String normalize(String text) {
        return text.strip().replaceAll("\\s+", " ").toLowerCase(Locale.ROOT);
    }

    private record Measurement(List<String> failures, List<String> improved) {}

    private static Measurement measure(String origin, List<Outcome> baseline, List<Outcome> candidate) {
        List<String> failures = new ArrayList<>();
        Map<String, Boolean> before = index(baseline, failures);
        Map<String, Boolean> after = index(candidate, failures);
        if (before.isEmpty()) failures.add("нет задач для замера");
        if (!failures.isEmpty()) return new Measurement(failures, List.of());
        if (!before.keySet().equals(after.keySet())) {
            return new Measurement(List.of("наборы задач до и после не совпадают"), List.of());
        }
        List<String> regressions = new ArrayList<>();
        List<String> improved = new ArrayList<>();
        boolean holdout = false;
        for (Map.Entry<String, Boolean> entry : before.entrySet()) {
            boolean was = entry.getValue();
            boolean now = after.get(entry.getKey());
            boolean held = origin == null || !origin.equals(entry.getKey());
            if (held) holdout = true;
            if (was && !now) regressions.add(entry.getKey());
            if (held && !was && now) improved.add(entry.getKey());
        }
        if (!holdout) failures.add("нет отложенных задач: улучшение только на задаче, где урок придуман, не считается");
        if (!regressions.isEmpty()) failures.add("регрессия на задачах: " + String.join(", ", regressions));
        if (holdout && improved.isEmpty() && regressions.isEmpty()) {
            failures.add("на отложенных задачах ничего не улучшилось");
        }
        return new Measurement(failures, improved);
    }

    private static Map<String, Boolean> index(List<Outcome> outcomes, List<String> failures) {
        Map<String, Boolean> map = new LinkedHashMap<>();
        if (outcomes == null) return map;
        for (Outcome outcome : outcomes) {
            if (outcome == null || outcome.task() == null || outcome.task().isBlank()) {
                failures.add("в замере есть задача без имени");
                continue;
            }
            if (map.containsKey(outcome.task())) failures.add("задача повторяется в замере: " + outcome.task());
            map.put(outcome.task(), outcome.solved());
        }
        return map;
    }
}
