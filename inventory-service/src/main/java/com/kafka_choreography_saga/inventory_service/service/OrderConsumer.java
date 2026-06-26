package com.kafka_choreography_saga.inventory_service.service;

import org.springframework.kafka.annotation.KafkaListener;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.stereotype.Service;

@Service
public class OrderConsumer {

    private final KafkaTemplate<String,String> kafkaTemplate;

    OrderConsumer(KafkaTemplate<String,String> kafkaTemplate) {
        this.kafkaTemplate = kafkaTemplate;
    }

    @KafkaListener(
            topics = "order-events",
            groupId = "order-group"
    )
    public void consume(String message) {
        System.out.println("Received: " + message);
        kafkaTemplate.send("inventory-status","inventory-stock-reserved");
    }
}
