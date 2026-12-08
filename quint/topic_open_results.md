| scenario | proposed | no_own_topic | no_name_wait | no_closing_retry | no_launcher_retry | no_create_lock | no_create_serial | no_finished_answer | today |
|---|---|---|---|---|---|---|---|---|---|
| live_bug | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| ready | ok | ok | ok | ok | ok | ok | ok | ok | ok |
| loading | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| starting | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| running | ok | ok | ok | ok | ok | ok | ok | ok | ok |
| closing | ok | ok | ok | NoAttachToClosing, AllAnswered, ExistingAttaches | AllAnswered, ExistingAttaches | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches, NoAttachToClosing |
| stopping | ok | ok | ok | ok | AllAnswered, ExistingAttaches | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| close_race | ok | ok | ok | NoAttachToClosing, AllAnswered, ExistingAttaches | AllAnswered, ExistingAttaches | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches, NoAttachToClosing |
| complete | ok | ok | ok | NoAttachToClosing, AllAnswered | AllAnswered | ok | ok | NoMisclassify | NoCreateError, NoMisclassify, AllAnswered, NoAttachToClosing |
| killed | ok | ok | ok | NoAttachToClosing, AllAnswered | AllAnswered | ok | ok | NoMisclassify | NoCreateError, NoMisclassify, AllAnswered, NoAttachToClosing |
| released | ok | ok | ok | NoAttachToClosing, AllAnswered | AllAnswered | ok | ok | NoMisclassify | NoCreateError, NoMisclassify, AllAnswered, NoAttachToClosing |
| hub_homed | ok | ok | NoMisclassify, OneNamePerFolder | ok | ok | ok | ok | ok | NoMisclassify, OneNamePerFolder, NoSecondManager |
| hub_down | ok | ok | ok | ok | ok | ok | ok | ok | ok |
| hub_flaky | ok | ok | ok | ok | ok | ok | ok | ok | ok |
| node_hub_down | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| no_topic | ok | ok | ok | ok | ok | OneNamePerFolder | NoSecondManager | ok | NoSecondManager |
| several_noname | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered |
| several_named | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| other_folder | ok | ok | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| same_name_other | ok | ok | ok | ok | ExistingAttaches | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
| slow_load | ok | AllAnswered, ExistingAttaches | ok | ok | ok | ok | ok | ok | NoCreateError, NoMisclassify, AllAnswered, ExistingAttaches |
