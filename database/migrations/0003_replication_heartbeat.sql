-- The lag probe's table (ADR-0014). make lag inserts rows into dbo.ReplicationHeartbeat on SQL Server, stamped with
-- SQL Server's clock; DMS copies id and sent_at here, and received_at takes Aurora's clock as each row lands. Both
-- clocks are AWS's synchronised time, so received_at - sent_at is the replication lag, whatever the probe's own
-- round trips take. Not application data: make verify leaves it out, and it goes with replication at decommissioning.
create table purchasedesk.replication_heartbeat
(
    id           integer       not null,
    sent_at      timestamp(3)  not null,
    -- clock_timestamp(), not now(): DMS applies changes in batches, and now() is the start of the batch's transaction.
    received_at  timestamp(3)  not null default (clock_timestamp() at time zone 'utc'),

    constraint pk_replication_heartbeat primary key (id)
);

grant select, insert, update, delete on purchasedesk.replication_heartbeat to dms;
