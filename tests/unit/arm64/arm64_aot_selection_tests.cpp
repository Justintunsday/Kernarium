// SPDX-License-Identifier: GPL-2.0-or-later
/* Whether the ahead-of-time component is on is decided by each run of a
 * process (a restart decides again), so each case runs in a process of its
 * own: the parent starts this program
 * again with the case named and the environment the case states, and the
 * child answers with its exit status. The component is on by default for the
 * release its blob was made from; the environment turns it off, a launch's
 * own word (--aot=) beats the environment, and no word runs a blob with a
 * release it was not made from. A session's end (the clean power-off whose
 * guest is released) lets the next session in the process choose again. */
#include "cpu/aot_selection.hpp"
#include "cpu/arm64/aot/aot_runtime.hpp"
#include "cpu/arm64/aot/aot_start_line.hpp"
#include "cpu/arm64/gadgets/executor.hpp"
#include "cpu/engine_factory.hpp"

#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <string_view>
#include <vector>

extern char **environ;

namespace {

namespace aot = uml::cpu::arm64::aot;
namespace start_line = uml::cpu::arm64::aot::start_line;
using uml::cpu::AotRelease;
using uml::cpu::AotSelection;

#define require(condition) \
	do { \
		if (!(condition)) { \
			std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, \
				#condition); \
			return 1; \
		} \
	} while (false)

struct Case final {
	const char *name;
	const char *environment; // DARWIN_UML_AOT, or nullptr for unset
	int (*run)();
};

/* The release the framework's blob was made from: what a launch of that
 * release states. */
AotRelease same_release()
{
	const auto release = aot::embedded_release();
	return release ? *release : AotRelease{};
}

AotRelease other_id()
{
	auto release = same_release();
	release.id = "another-release";
	return release;
}

AotRelease other_system()
{
	auto release = same_release();
	release.system_sha256[0] ^= 1U;
	return release;
}

AotRelease other_manifest()
{
	auto release = same_release();
	release.manifest_sha256[0] ^= 1U;
	return release;
}

/* A staged unsigned proof states two manifest digests: the staged file's own
 * and the file it was staged from, the one an artifact of the proof as built
 * names. The blob here names this program's own manifest digest. */
AotRelease staged_as_built_names_the_blob()
{
	auto release = same_release();
	release.manifest_sha256[0] ^= 1U;
	release.has_as_built = true;
	release.as_built_manifest_sha256 = same_release().manifest_sha256;
	return release;
}

AotRelease staged_file_names_the_blob()
{
	auto release = same_release();
	release.has_as_built = true;
	release.as_built_manifest_sha256 = same_release().manifest_sha256;
	release.as_built_manifest_sha256[1] ^= 1U;
	return release;
}

AotRelease staged_names_neither()
{
	auto release = same_release();
	release.manifest_sha256[0] ^= 1U;
	release.has_as_built = true;
	release.as_built_manifest_sha256 = same_release().manifest_sha256;
	release.as_built_manifest_sha256[0] ^= 2U;
	return release;
}

/* Whatever the process writes to stderr between construction and finish():
 * a case runs in a process of its own, so the descriptor is the case's. */
class StderrCapture final {
public:
	StderrCapture()
	{
		std::fflush(stderr);
		file_ = std::tmpfile();
		saved_ = ::dup(STDERR_FILENO);
		if (file_ != nullptr && saved_ >= 0)
			::dup2(::fileno(file_), STDERR_FILENO);
	}

	[[nodiscard]] std::string finish()
	{
		std::fflush(stderr);
		if (saved_ >= 0) {
			::dup2(saved_, STDERR_FILENO);
			::close(saved_);
			saved_ = -1;
		}
		std::string text;
		if (file_ != nullptr) {
			std::rewind(file_);
			char buffer[512];
			std::size_t count;
			while ((count = std::fread(buffer, 1, sizeof(buffer), file_)) > 0)
				text.append(buffer, count);
			std::fclose(file_);
			file_ = nullptr;
		}
		return text;
	}

private:
	std::FILE *file_{};
	int saved_{-1};
};

/* The first 12 hex digits of a digest, as the line shows it. */
std::string hex12(const std::array<std::uint8_t, 32> &digest)
{
	static constexpr char digits[] = "0123456789abcdef";
	std::string text;
	for (std::size_t index = 0; index < 6; ++index) {
		text.push_back(digits[digest[index] >> 4U]);
		text.push_back(digits[digest[index] & 15U]);
	}
	return text;
}

std::string id_of(const AotRelease &release)
{
	return std::string{release.id};
}

std::size_t lines_in(const std::string &text)
{
	std::size_t count = 0;
	for (const char character : text)
		count += character == '\n';
	return count;
}

const std::string refusal_tail =
	"; the launch asked for it and does not start\n";

/* A start says what it decided in one line, and each call to select() says
 * it once: the blob that is entered names its release and size, and every
 * blob that is present and not entered gives the reason. */
int an_entered_blob_says_so(AotSelection selection)
{
	const auto release = same_release();
	StderrCapture capture;
	const bool kept = aot::select(selection, &release);
	const auto text = capture.finish();
	require(kept);
	require(lines_in(text) == 1);
	const std::string head = "Darwin AOT: entered release " +
		id_of(release) + " (blob ";
	require(text.starts_with(head));
	require(text.ends_with(" libraries)\n"));
	require(text.find('/') == std::string::npos);
	return 0;
}

int the_blob_entered_automatically_says_so()
{
	return an_entered_blob_says_so(AotSelection::automatic);
}

int the_blob_entered_on_request_says_so()
{
	return an_entered_blob_says_so(AotSelection::on);
}

int the_launch_setting_off_says_so()
{
	const auto release = same_release();
	StderrCapture capture;
	require(aot::select(AotSelection::off, &release));
	const auto text = capture.finish();
	require(text ==
		"Darwin AOT: not entered: turned off by the launch setting\n");
	return 0;
}

int a_launch_that_turned_it_off_gives_its_reason()
{
	const auto release = same_release();
	StderrCapture capture;
	require(aot::select(AotSelection::off, &release,
		"the JIT's cache budget leaves no room for it"));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: turned off for this launch: "
			"the JIT's cache budget leaves no room for it\n");
	return 0;
}

int the_environment_off_says_so()
{
	const auto release = same_release();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &release));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: turned off by DARWIN_UML_AOT=0\n");
	return 0;
}

/* A launch's own `on` beats the environment, and says it entered. */
int the_environment_off_does_not_silence_a_launch_that_insists()
{
	const auto release = same_release();
	StderrCapture capture;
	require(aot::select(AotSelection::on, &release));
	const auto text = capture.finish();
	require(text.starts_with("Darwin AOT: entered release "));
	require(lines_in(text) == 1);
	return 0;
}

int a_launch_that_states_no_release_says_so()
{
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, nullptr));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: the launch states no release\n");
	return 0;
}

int a_launch_that_insists_and_states_no_release_says_so()
{
	StderrCapture capture;
	require(!aot::select(AotSelection::on, nullptr));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: the launch states no release" +
			refusal_tail);
	return 0;
}

/* Another ID, another manifest or another system partition: the line names
 * the part that differs and no other, the digests to 12 hex digits. */
template<AotRelease (*Release)(), int Part>
std::string the_part_that_differs()
{
	const auto blob = same_release();
	const auto booted = Release();
	if (Part == 0)
		return "release ID differs (blob " + id_of(blob) + ", booted " +
			id_of(booted) + ")";
	if (Part == 1)
		return "manifest digest differs (blob " +
			hex12(blob.manifest_sha256) + ", booted " +
			hex12(booted.manifest_sha256) + ")";
	return "system digest differs (blob " + hex12(blob.system_sha256) +
		", booted " + hex12(booted.system_sha256) + ")";
}

template<AotRelease (*Release)(), int Part>
int another_release_says_what_differs()
{
	const auto booted = Release();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &booted));
	const auto text = capture.finish();
	const auto expected = "Darwin AOT: not entered: " +
		the_part_that_differs<Release, Part>() + "\n";
	require(text == expected);
	return 0;
}

template<AotRelease (*Release)(), int Part>
int a_launch_that_insists_on_another_release_says_so()
{
	const auto booted = Release();
	StderrCapture capture;
	require(!aot::select(AotSelection::on, &booted));
	const auto text = capture.finish();
	const auto expected = "Darwin AOT: not entered: " +
		the_part_that_differs<Release, Part>() + refusal_tail;
	require(text == expected);
	return 0;
}

AotRelease nothing_is_the_same()
{
	auto release = same_release();
	release.id = "another-release";
	release.manifest_sha256[0] ^= 1U;
	release.system_sha256[0] ^= 1U;
	return release;
}

int every_part_that_differs_is_named()
{
	const auto booted = nothing_is_the_same();
	const auto blob = same_release();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &booted));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: release ID differs (blob " +
			id_of(blob) + ", booted another-release); manifest digest "
			"differs (blob " + hex12(blob.manifest_sha256) +
			", booted " + hex12(booted.manifest_sha256) +
			"); system digest differs (blob " + hex12(blob.system_sha256) +
			", booted " + hex12(booted.system_sha256) + ")\n");
	return 0;
}

/* A session that ran without the component keeps doing so, and the line of
 * the start that meets it says so. */
/* A staged proof is made from by a blob that names either of its manifest
 * digests, and by no third: the line of a refusal names the blob's digest and
 * both the booted ones. */
template<AotRelease (*Release)()>
int a_staged_proof_enters_a_blob_that_names_either_digest()
{
	const auto booted = Release();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &booted));
	const auto text = capture.finish();
	require(aot::enabled());
	require(lines_in(text) == 1);
	require(text.starts_with("Darwin AOT: entered release " + id_of(booted) +
		" (blob "));
	return 0;
}

std::string staged_neither_line(const AotRelease &booted)
{
	const auto blob = same_release();
	return "Darwin AOT: not entered: manifest digest differs (blob " +
		hex12(blob.manifest_sha256) + ", booted " +
		hex12(booted.manifest_sha256) + " or " +
		hex12(booted.as_built_manifest_sha256) + ")";
}

int a_staged_proof_that_names_neither_digest_says_both()
{
	const auto booted = staged_names_neither();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &booted));
	const auto text = capture.finish();
	require(!aot::enabled());
	require(text == staged_neither_line(booted) + "\n");
	return 0;
}

int a_launch_that_insists_on_a_staged_proof_that_names_neither_says_both()
{
	const auto booted = staged_names_neither();
	StderrCapture capture;
	require(!aot::select(AotSelection::on, &booted));
	const auto text = capture.finish();
	require(text == staged_neither_line(booted) + refusal_tail);
	/* The refusal decided nothing: the launch that follows is its own. */
	const auto same = same_release();
	require(aot::select(AotSelection::automatic, &same));
	require(aot::enabled());
	return 0;
}

int a_session_that_runs_without_it_says_so()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, nullptr));
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &release));
	const auto text = capture.finish();
	require(text ==
		"Darwin AOT: not entered: this session already runs without it\n");
	return 0;
}

int a_session_that_runs_without_it_refuses_a_launch_that_insists_and_says_so()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, nullptr));
	StderrCapture capture;
	require(!aot::select(AotSelection::on, &release));
	const auto text = capture.finish();
	require(text == "Darwin AOT: not entered: this session already runs "
			"without it" + refusal_tail);
	return 0;
}

/* Each call to select() writes one line: a restart in the process decides
 * again and says so once, never twice for one decision. */
int each_start_writes_one_line()
{
	const auto release = same_release();
	const auto other = other_manifest();
	StderrCapture capture;
	require(aot::select(AotSelection::automatic, &release));
	require(aot::select(AotSelection::on, &release));
	require(aot::select(AotSelection::automatic, &other));
	require(!aot::select(AotSelection::on, &other));
	require(aot::select(AotSelection::off, &release));
	const auto text = capture.finish();
	require(lines_in(text) == 5);
	return 0;
}

int the_factory_says_it_too()
{
	const auto other = other_id();
	StderrCapture capture;
	require(uml::cpu::select_aot(AotSelection::automatic, &other));
	const auto text = capture.finish();
	require(lines_in(text) == 1);
	require(text.starts_with("Darwin AOT: not entered: release ID differs"));
	return 0;
}

/* The reasons that need a blob this program does not carry, stated as facts
 * to the pieces the runtime's line is made of: a blob that is not valid is
 * the first reason after the launch's and the environment's own words, and
 * the line carries no path and no more than 12 digits of a digest. */
std::string line_of(const start_line::Facts &facts, bool refused = false)
{
	start_line::Line line;
	start_line::say_not_entered(line, facts, refused);
	return std::string{line.view()};
}

int a_blob_that_is_not_valid_says_so()
{
	const auto booted = same_release();
	start_line::Facts facts;
	facts.valid = false;
	facts.booted = &booted;
	require(line_of(facts) ==
		"Darwin AOT: not entered: the blob is not valid\n");
	/* Before the release is looked at: a mismatch is not named. */
	facts.selection = AotSelection::on;
	require(line_of(facts, true) ==
		"Darwin AOT: not entered: the blob is not valid" + refusal_tail);
	/* The launch's and the environment's words come first. */
	facts.selection = AotSelection::off;
	require(line_of(facts) ==
		"Darwin AOT: not entered: turned off by the launch setting\n");
	facts.selection = AotSelection::automatic;
	facts.environment_off = true;
	require(line_of(facts) ==
		"Darwin AOT: not entered: turned off by DARWIN_UML_AOT=0\n");
	return 0;
}

int the_digests_are_shown_to_twelve_digits_and_the_id_is_cleaned()
{
	start_line::Facts facts;
	facts.valid = true;
	facts.blob.id = "blob-id";
	facts.blob.manifest_sha256.fill(0xab);
	facts.blob.system_sha256.fill(0xcd);
	AotRelease booted;
	booted.id = "Bad/Id";
	booted.manifest_sha256.fill(0x12);
	booted.system_sha256.fill(0x34);
	facts.booted = &booted;
	require(line_of(facts) ==
		"Darwin AOT: not entered: release ID differs (blob blob-id, "
		"booted ?ad??d); manifest digest differs (blob abababababab, "
		"booted 121212121212); system digest differs (blob cdcdcdcdcdcd, "
		"booted 343434343434)\n");
	return 0;
}

int a_line_is_cut_before_it_overruns_and_keeps_its_end()
{
	start_line::Line line;
	for (int index = 0; index < 400; ++index)
		line.text("overrun ");
	const auto text = line.view();
	require(!text.empty() && text.back() == '\n');
	require(text.size() <= 768);
	return 0;
}

int the_blob_names_a_release()
{
	const auto release = aot::embedded_release();
	require(release.has_value());
	require(!release->id.empty());
	return 0;
}

int same_release_is_on()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	return 0;
}

int environment_turns_it_off()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(!aot::enabled());
	return 0;
}

int environment_one_is_on()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	return 0;
}

int other_values_are_the_default()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	return 0;
}

int launch_off_beats_the_default()
{
	const auto release = same_release();
	require(aot::select(AotSelection::off, &release));
	require(!aot::enabled());
	return 0;
}

int launch_on_beats_the_environment()
{
	const auto release = same_release();
	require(aot::select(AotSelection::on, &release));
	require(aot::enabled());
	return 0;
}

/* Another release, or the same ID with another manifest or system partition,
 * is not the system the blob was made from: off by default, and a launch
 * that insists on the component does not start. Nothing is latched by the
 * refusal. */
template<AotRelease (*Release)()>
int a_release_the_blob_does_not_fit()
{
	const auto release = Release();
	require(aot::select(AotSelection::automatic, &release));
	require(!aot::enabled());
	return 0;
}

template<AotRelease (*Release)()>
int a_launch_that_insists_on_another_release_fails()
{
	const auto release = Release();
	require(!aot::select(AotSelection::on, &release));
	/* The refusal decided nothing: the launch that follows is its own. */
	const auto same = same_release();
	require(aot::select(AotSelection::automatic, &same));
	require(aot::enabled());
	return 0;
}

/* A guest that is not an Android release states none. It gets no
 * ahead-of-time code: the answer is off before any executor exists, and an
 * executor made after it holds no state of the component (no tables, which a
 * binder allocates on its first lookup). */
int a_guest_with_no_release_pays_nothing()
{
	require(aot::select(AotSelection::automatic, nullptr));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor executor;
	require(!executor.aot_selected());
	return 0;
}

int a_guest_with_no_release_refuses_on()
{
	require(!aot::select(AotSelection::on, nullptr));
	require(aot::select(AotSelection::off, nullptr));
	require(!aot::enabled());
	return 0;
}

int a_release_launch_is_on_for_an_executor()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	uml::cpu::arm64::gadgets::GadgetExecutor executor;
	require(executor.aot_selected());
	return 0;
}

/* A process whose launch selected nothing never enters the component (a
 * diagnostics build, which tests drive without a launch, answers with the
 * environment instead). */
int an_undecided_process_is_off()
{
#if UML_AOT_DIAGNOSTICS
	return 0;
#else
	require(!aot::enabled());
	return 0;
#endif
}

/* A run that starts again in the process decides again. The executors of a
 * run read the answer once, when they are made, so the first run's executor
 * keeps what it was made with and the next run's is made with the new
 * answer. */
int a_restart_with_the_same_release_stays_on()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	uml::cpu::arm64::gadgets::GadgetExecutor first;
	require(first.aot_selected());
	require(aot::select(AotSelection::on, &release));
	require(aot::select(AotSelection::automatic, &release));
	uml::cpu::arm64::gadgets::GadgetExecutor second;
	require(second.aot_selected());
	return 0;
}

/* The release changed under a launch that began on the component: under
 * `automatic` the next run is not a failure, it runs on the engine, and none
 * of its executors enters the blob. */
template<AotRelease (*Release)()>
int a_restart_with_another_release_runs_on_the_engine()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	uml::cpu::arm64::gadgets::GadgetExecutor first;
	require(first.aot_selected());
	const auto other = Release();
	require(aot::select(AotSelection::automatic, &other));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor second;
	require(!second.aot_selected());
	/* Nor does the run after it enter it before its release fits again. */
	require(aot::select(AotSelection::automatic, &other));
	uml::cpu::arm64::gadgets::GadgetExecutor third;
	require(!third.aot_selected());
	return 0;
}

/* A launch that insists on the component still does not start on a release
 * the blob does not fit, whatever the process ran before. */
int a_restart_that_insists_on_another_release_fails()
{
	const auto release = same_release();
	require(aot::select(AotSelection::on, &release));
	const auto other = other_system();
	require(!aot::select(AotSelection::on, &other));
	/* The refusal decided nothing: the process still runs it for this one. */
	require(aot::enabled());
	require(aot::select(AotSelection::on, &release));
	return 0;
}

/* A process that ran without the component does not turn it on later: a run
 * under `automatic` that the blob fits again runs on the engine, and one that
 * insists on it does not start. */
int a_restart_after_a_mismatch_stays_on_the_engine()
{
	const auto release = same_release();
	const auto other = other_manifest();
	require(aot::select(AotSelection::automatic, &other));
	require(!aot::enabled());
	require(aot::select(AotSelection::automatic, &release));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor executor;
	require(!executor.aot_selected());
	require(!aot::select(AotSelection::on, &release));
	require(!aot::enabled());
	return 0;
}

/* A launch's own `off` is per run too. */
int a_restart_that_says_off_runs_on_the_engine()
{
	const auto release = same_release();
	require(aot::select(AotSelection::on, &release));
	require(aot::select(AotSelection::off, &release));
	require(!aot::enabled());
	require(aot::select(AotSelection::automatic, &release));
	require(!aot::enabled());
	return 0;
}

int a_late_on_is_refused_after_off()
{
	const auto release = same_release();
	require(aot::select(AotSelection::off, &release));
	require(!aot::enabled());
	require(!aot::select(AotSelection::on, &release));
	require(aot::select(AotSelection::off, &release));
	return 0;
}

/* A process that ran without the component stays off for the rest of that
 * session, a restart included, but a session ends with Android's clean
 * power-off and the release of its guest (the loader then reuses the process
 * for the next start). That end gives the next session its own choice: a
 * person who turned the component off and then on again gets it at the next
 * start, in the same process. */
int a_new_session_after_an_off_start_can_select_the_component()
{
	/* The off start: a launch that states no release (the person's choice). */
	require(aot::select(AotSelection::automatic, nullptr));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor off;
	require(!off.aot_selected());
	/* A restart inside the session decides the same. */
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(!aot::enabled());
	require(!aot::select(AotSelection::on, &release));
	/* The session ends; the next one states the release. */
	aot::end_session();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor on;
	require(on.aot_selected());
	return 0;
}

int a_new_session_after_an_off_start_can_insist_on_the_component()
{
	require(aot::select(AotSelection::automatic, nullptr));
	aot::end_session();
	const auto release = same_release();
	require(aot::select(AotSelection::on, &release));
	require(aot::enabled());
	return 0;
}

/* The other way: the component ran, the person turned it off, and the next
 * session runs on the engine; turned on again, the one after has it. */
int a_new_session_after_an_on_start_can_be_off_and_on_again()
{
	const auto release = same_release();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	aot::end_session();
	require(aot::select(AotSelection::automatic, nullptr));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor off;
	require(!off.aot_selected());
	aot::end_session();
	require(aot::select(AotSelection::automatic, &release));
	require(aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor on;
	require(on.aot_selected());
	return 0;
}

/* A new session takes the component only for the release it was made from,
 * after an off start as at any boot: the release is validated at every boot,
 * the session's end only lets the choice be made again. */
template<AotRelease (*Release)()>
int a_new_session_after_an_off_start_still_checks_the_release()
{
	require(aot::select(AotSelection::automatic, nullptr));
	aot::end_session();
	const auto other = Release();
	require(!aot::select(AotSelection::on, &other));
	require(aot::select(AotSelection::automatic, &other));
	require(!aot::enabled());
	uml::cpu::arm64::gadgets::GadgetExecutor mismatched;
	require(!mismatched.aot_selected());
	/* That session ran without it, and so stays: a restart does not turn it
	 * on. The session after it can. */
	const auto same = same_release();
	require(aot::select(AotSelection::automatic, &same));
	require(!aot::enabled());
	require(!aot::select(AotSelection::on, &same));
	aot::end_session();
	require(aot::select(AotSelection::on, &same));
	require(aot::enabled());
	return 0;
}

/* The runtime reaches the component through the engine factory, whichever
 * engine runs, so the factory must carry the build's own choice: a factory
 * compiled without the component would keep it off for every launch. */
int the_factory_selects_the_component()
{
	const auto release = same_release();
	require(uml::cpu::select_aot(AotSelection::automatic, &release));
	require(aot::enabled());
	return 0;
}

int the_factory_refuses_a_release_the_blob_does_not_fit()
{
	const auto other = other_id();
	require(!uml::cpu::select_aot(AotSelection::on, &other));
	require(uml::cpu::select_aot(AotSelection::automatic, &other));
	require(!aot::enabled());
	return 0;
}

int the_factory_ends_a_session_and_puts_a_choice_back()
{
	const auto release = same_release();
	require(uml::cpu::select_aot(AotSelection::off, &release));
	require(!aot::enabled());
	const int off = uml::cpu::aot_choice();
	require(off == aot::choice());
	uml::cpu::end_aot_session();
	require(uml::cpu::select_aot(AotSelection::on, &release));
	require(aot::enabled());
	uml::cpu::restore_aot_choice(off);
	require(!aot::enabled());
	return 0;
}

/* A blob of two libraries of two text pages each, laid out the way
 * tools/aot/rewrite.py lays one out: the header, the library records, ENTER,
 * a unit of 16 KiB for each library holding its entry table and stored page
 * hashes, and the page-digest hash of 16 slots. */
struct Blob final {
	static constexpr std::size_t records = 256, enter = 1024,
		unit_size = 16384, hash = enter + 3 * unit_size, slots = 16,
		size = hash + 16 * slots;
	std::vector<std::uint8_t> bytes = std::vector<std::uint8_t>(size);

	void put32(std::size_t at, std::uint32_t value)
	{
		std::memcpy(&bytes[at], &value, sizeof(value));
	}
	void put64(std::size_t at, std::uint64_t value)
	{
		std::memcpy(&bytes[at], &value, sizeof(value));
	}
	[[nodiscard]] static std::size_t unit(unsigned library)
	{
		return enter + unit_size * (library + 1);
	}
	/* The library records (tools/aot/rewrite.py: build_blob). */
	[[nodiscard]] static std::size_t record(unsigned library)
	{
		return records + 256 * library;
	}
	Blob()
	{
		std::memcpy(bytes.data(), "UMLAOT20", 8);
		put32(8, 3);                   /* layout version */
		put32(12, 256);                /* header size */
		put32(16, 2);                  /* libraries */
		put32(20, records);
		put32(24, enter);
		put32(28, hash);
		put32(32, slots);
		for (unsigned library = 0; library < 2; ++library) {
			const auto at = record(library);
			put64(at + 152, 0x1000);              /* table_base */
			put64(at + 160, 0x3000);              /* table_end */
			put32(at + 168, unit(library) + 0x100); /* table_offset */
			put32(at + 172, 0x800);               /* table_words */
			put32(at + 180, 2);                   /* pages */
			put32(at + 200, unit(library));       /* unit_offset */
			put32(at + 204, unit(library) + 0x40); /* page_hashes */
		}
		/* Two digests, each at the slot its low bits name: the second page
		 * of the second library, and the first of the first. */
		put64(hash + 16 * 4, 0x1234);
		put32(hash + 16 * 4 + 8, 1);
		put32(hash + 16 * 4 + 12, 1);
		put64(hash + 16 * 8, 0x5678);
		put32(hash + 16 * 8 + 8, 0);
		put32(hash + 16 * 8 + 12, 0);
	}
	[[nodiscard]] bool sound(std::size_t length = size) const
	{
		return aot::blob_layout_is_sound(bytes.data(), length);
	}
};

/* The directory is admitted once, from the blob's header, its library
 * records and its page-digest hash, and a lookup then indexes the records and
 * the tables from what they hold. A layout that puts any of them where the
 * reader would run past a unit, a table or the blob, or that names a library
 * or a page the blob does not hold, or that leaves the hash no empty slot (a
 * lookup of a digest it lacks would probe for ever), is not admitted. */
int a_malformed_layout_is_not_admitted()
{
	{
		Blob good;
		require(good.sound());
	}
	struct Edit final {
		const char *what;
		void (*apply)(Blob &);
	};
	const Edit edits[] = {
		{"no library", [](Blob &b) { b.put32(16, 0); }},
		{"records overlap ENTER", [](Blob &b) { b.put32(24, 512); }},
		{"ENTER past the blob", [](Blob &b) { b.put32(24, Blob::size); }},
		{"records before the header ends",
			[](Blob &b) { b.put32(20, 64); }},
		{"no hash slot", [](Blob &b) { b.put32(32, 0); }},
		{"hash slots not a power of two", [](Blob &b) { b.put32(32, 12); }},
		{"hash runs past the blob",
			[](Blob &b) { b.put32(28, Blob::size - 8); }},
		{"hash past the blob", [](Blob &b) { b.put32(28, Blob::size + 4); }},
		{"units out of order", [](Blob &b) {
			b.put32(Blob::record(1) + 200, Blob::unit(0)); }},
		{"unit before ENTER", [](Blob &b) {
			b.put32(Blob::record(0) + 200, Blob::enter); }},
		{"unit at the hash", [](Blob &b) {
			b.put32(Blob::record(1) + 200, Blob::hash); }},
		{"table span unaligned", [](Blob &b) {
			b.put64(Blob::record(0) + 160, 0x3002); }},
		{"table span reversed", [](Blob &b) {
			b.put64(Blob::record(0) + 152, 0x4000); }},
		{"table words are not its span", [](Blob &b) {
			b.put32(Blob::record(0) + 172, 0x7f0); }},
		{"table before its unit", [](Blob &b) {
			b.put32(Blob::record(1) + 168, Blob::unit(1) - 20); }},
		{"table runs past its unit", [](Blob &b) {
			b.put32(Blob::record(0) + 168, Blob::unit(1) - 20); }},
		{"last group's anchor past the blob", [](Blob &b) {
			b.put32(Blob::record(1) + 168, Blob::hash - 2559); }},
		{"too few pages for the span", [](Blob &b) {
			b.put32(Blob::record(0) + 180, 1); }},
		{"page hashes past their unit", [](Blob &b) {
			b.put32(Blob::record(0) + 204, Blob::unit(1) - 32); }},
		{"hash names a library the blob lacks", [](Blob &b) {
			b.put32(Blob::hash + 16 * 4 + 8, 2); }},
		{"hash names a page the library lacks", [](Blob &b) {
			b.put32(Blob::hash + 16 * 8 + 12, 2); }},
		{"hash with no empty slot", [](Blob &b) {
			for (unsigned slot = 0; slot < Blob::slots; ++slot) {
				b.put64(Blob::hash + 16 * slot, 0x100 + slot);
				b.put32(Blob::hash + 16 * slot + 8, 0);
				b.put32(Blob::hash + 16 * slot + 12, 0);
			} }},
	};
	for (const auto &edit : edits) {
		Blob blob;
		edit.apply(blob);
		if (blob.sound()) {
			std::fprintf(stderr, "admitted: %s\n", edit.what);
			return 1;
		}
	}
	/* Nor is a blob cut short of what its header names. */
	Blob cut;
	require(!cut.sound(Blob::size - 1));
	require(!cut.sound(Blob::hash));
	require(!cut.sound(100));
	return 0;
}

const Case cases[]{
	{"malformed_layout_is_not_admitted", nullptr,
		a_malformed_layout_is_not_admitted},
	{"blob_names_a_release", nullptr, the_blob_names_a_release},
	{"same_release_is_on", nullptr, same_release_is_on},
	{"environment_turns_it_off", "0", environment_turns_it_off},
	{"environment_one_is_on", "1", environment_one_is_on},
	{"other_values_are_the_default", "yes", other_values_are_the_default},
	{"launch_off", nullptr, launch_off_beats_the_default},
	{"launch_on", "0", launch_on_beats_the_environment},
	{"other_id_is_off", nullptr, a_release_the_blob_does_not_fit<other_id>},
	{"other_system_is_off", nullptr,
		a_release_the_blob_does_not_fit<other_system>},
	{"other_manifest_is_off", nullptr,
		a_release_the_blob_does_not_fit<other_manifest>},
	{"other_id_fails_on", nullptr,
		a_launch_that_insists_on_another_release_fails<other_id>},
	{"other_system_fails_on", nullptr,
		a_launch_that_insists_on_another_release_fails<other_system>},
	{"other_manifest_fails_on", nullptr,
		a_launch_that_insists_on_another_release_fails<other_manifest>},
	{"no_release_pays_nothing", nullptr, a_guest_with_no_release_pays_nothing},
	{"no_release_refuses_on", nullptr, a_guest_with_no_release_refuses_on},
	{"release_launch_selects_executor", nullptr,
		a_release_launch_is_on_for_an_executor},
	{"undecided_is_off", nullptr, an_undecided_process_is_off},
	{"restart_same_release_stays_on", nullptr,
		a_restart_with_the_same_release_stays_on},
	{"restart_other_id_runs_on_the_engine", nullptr,
		a_restart_with_another_release_runs_on_the_engine<other_id>},
	{"restart_other_system_runs_on_the_engine", nullptr,
		a_restart_with_another_release_runs_on_the_engine<other_system>},
	{"restart_other_manifest_runs_on_the_engine", nullptr,
		a_restart_with_another_release_runs_on_the_engine<other_manifest>},
	{"restart_insisting_on_another_release_fails", nullptr,
		a_restart_that_insists_on_another_release_fails},
	{"restart_after_a_mismatch_stays_on_the_engine", nullptr,
		a_restart_after_a_mismatch_stays_on_the_engine},
	{"restart_that_says_off_runs_on_the_engine", nullptr,
		a_restart_that_says_off_runs_on_the_engine},
	{"late_on_after_off", "1", a_late_on_is_refused_after_off},
	{"new_session_after_off_selects", nullptr,
		a_new_session_after_an_off_start_can_select_the_component},
	{"new_session_after_off_insists", nullptr,
		a_new_session_after_an_off_start_can_insist_on_the_component},
	{"new_session_after_on_can_be_off_and_on_again", nullptr,
		a_new_session_after_an_on_start_can_be_off_and_on_again},
	{"new_session_after_off_checks_other_id", nullptr,
		a_new_session_after_an_off_start_still_checks_the_release<other_id>},
	{"new_session_after_off_checks_other_system", nullptr,
		a_new_session_after_an_off_start_still_checks_the_release<
			other_system>},
	{"new_session_after_off_checks_other_manifest", nullptr,
		a_new_session_after_an_off_start_still_checks_the_release<
			other_manifest>},
	{"line_entered_automatic", nullptr, the_blob_entered_automatically_says_so},
	{"line_entered_on", nullptr, the_blob_entered_on_request_says_so},
	{"line_launch_off", nullptr, the_launch_setting_off_says_so},
	{"line_forced_off", nullptr, a_launch_that_turned_it_off_gives_its_reason},
	{"line_environment_off", "0", the_environment_off_says_so},
	{"line_environment_off_on_wins", "0",
		the_environment_off_does_not_silence_a_launch_that_insists},
	{"line_no_release", nullptr, a_launch_that_states_no_release_says_so},
	{"line_no_release_on", nullptr,
		a_launch_that_insists_and_states_no_release_says_so},
	{"line_other_id", nullptr, another_release_says_what_differs<other_id, 0>},
	{"line_other_manifest", nullptr,
		another_release_says_what_differs<other_manifest, 1>},
	{"line_other_system", nullptr,
		another_release_says_what_differs<other_system, 2>},
	{"line_other_id_on", nullptr,
		a_launch_that_insists_on_another_release_says_so<other_id, 0>},
	{"line_other_manifest_on", nullptr,
		a_launch_that_insists_on_another_release_says_so<other_manifest, 1>},
	{"line_other_system_on", nullptr,
		a_launch_that_insists_on_another_release_says_so<other_system, 2>},
	{"line_every_part", nullptr, every_part_that_differs_is_named},
	{"staged_as_built_enters", nullptr,
		a_staged_proof_enters_a_blob_that_names_either_digest<
			staged_as_built_names_the_blob>},
	{"staged_file_enters", nullptr,
		a_staged_proof_enters_a_blob_that_names_either_digest<
			staged_file_names_the_blob>},
	{"staged_neither_says_both", nullptr,
		a_staged_proof_that_names_neither_digest_says_both},
	{"staged_neither_on_says_both", nullptr,
		a_launch_that_insists_on_a_staged_proof_that_names_neither_says_both},
	{"line_session_off", nullptr, a_session_that_runs_without_it_says_so},
	{"line_session_off_on", nullptr,
		a_session_that_runs_without_it_refuses_a_launch_that_insists_and_says_so},
	{"line_one_per_start", nullptr, each_start_writes_one_line},
	{"line_factory", nullptr, the_factory_says_it_too},
	{"line_not_valid", nullptr, a_blob_that_is_not_valid_says_so},
	{"line_digests_and_id", nullptr,
		the_digests_are_shown_to_twelve_digits_and_the_id_is_cleaned},
	{"line_overrun", nullptr, a_line_is_cut_before_it_overruns_and_keeps_its_end},
	{"factory_selects", nullptr, the_factory_selects_the_component},
	{"factory_refuses_another_release", nullptr,
		the_factory_refuses_a_release_the_blob_does_not_fit},
	{"factory_ends_a_session_and_restores", nullptr,
		the_factory_ends_a_session_and_puts_a_choice_back},
};

int run_child(const Case &test)
{
	return test.run();
}

int run_parent(const char *program)
{
	int failures = 0;
	for (const auto &test : cases) {
		std::vector<std::string> environment;
		for (char **entry = environ; *entry != nullptr; ++entry)
			if (std::strncmp(*entry, "DARWIN_UML_AOT", 14) != 0)
				environment.emplace_back(*entry);
		if (test.environment != nullptr)
			environment.push_back(
				std::string{"DARWIN_UML_AOT="} + test.environment);
		std::vector<char *> envp;
		for (auto &entry : environment)
			envp.push_back(entry.data());
		envp.push_back(nullptr);
		std::string program_copy{program};
		std::string case_name{test.name};
		char *argv[]{program_copy.data(), case_name.data(), nullptr};
		pid_t child{};
		if (posix_spawn(&child, program, nullptr, nullptr, argv,
			    envp.data()) != 0) {
			std::fprintf(stderr, "%s: cannot start the case\n", test.name);
			++failures;
			continue;
		}
		int status{};
		if (waitpid(child, &status, 0) != child || !WIFEXITED(status) ||
		    WEXITSTATUS(status) != 0) {
			std::fprintf(stderr, "%s: failed\n", test.name);
			++failures;
		}
	}
	if (failures == 0)
		std::printf("the component is on by default for the release it was "
			    "made from, the environment turns it off, a launch's "
			    "word wins, and no other release gets it\n");
	return failures == 0 ? 0 : 1;
}

} // namespace

int main(int argc, char **argv)
{
	if (argc == 2) {
		for (const auto &test : cases)
			if (std::strcmp(argv[1], test.name) == 0)
				return run_child(test);
		return 2;
	}
	return run_parent(argv[0]);
}
